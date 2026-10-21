#!/usr/bin/env python3
"""Recover interrupted Darwin host-prebuilt checkouts from partial AOSP clones.

The Android Emulator source checkout is intentionally a partial clone. A
normal read-tree can ask the promisor remote for thousands of blobs in one
request and hang on a slow connection. This utility discovers only the files
needed by the Darwin host build, fetches missing blobs in small bounded
batches, and then materializes those files with a non-cone sparse checkout.

It is deliberately limited to:

* platform/prebuilts/android-emulator-build/common
* prebuilts/clang/host/darwin-x86
* prebuilts/studio/jdk
* prebuilts/android-emulator-build/qt
* prebuilts/android-emulator-build/archive

It does not run repo sync, select a different revision, initialize a guest,
or change any Android/Play Integrity behavior.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Iterable, Sequence


SOURCE_DEFAULT = (
    Path.home()
    / "Library"
    / "Developer"
    / "MeoMeoPlayer"
    / "AndroidEngine"
    / "source"
)
REPORT_DEFAULT = (
    Path.home()
    / "Library"
    / "Developer"
    / "MeoMeoPlayer"
    / "AndroidEngine"
    / "provenance"
    / "checkout-repair-report.json"
)
DISK_FLOOR_GIB = 60.0
FETCH_TIMEOUT_SECONDS = 240
FETCH_LOW_SPEED_SECONDS = 180
FETCH_RETRIES = 2
SPARSE_MARKER = "# MeoMeoPlayer AndroidEngine managed sparse-checkout v1"

PROJECTS = {
    # These are local repo project/worktree paths. The manifest remote project
    # for common has the platform/ prefix, but repo stores its local project
    # gitdir at .repo/projects/prebuilts/android-emulator-build/common.git.
    "common": "prebuilts/android-emulator-build/common",
    "clang": "prebuilts/clang/host/darwin-x86",
    "jdk": "prebuilts/studio/jdk",
    "qt": "prebuilts/android-emulator-build/qt",
    "archive": "prebuilts/android-emulator-build/archive",
}


class RepairError(RuntimeError):
    """A bounded recovery precondition or operation failed."""


@dataclass(frozen=True)
class TreeEntry:
    mode: str
    kind: str
    oid: str
    path: str


class Reporter:
    def __init__(self) -> None:
        self.lines: list[str] = []

    def emit(self, message: str) -> None:
        self.lines.append(message)
        print(message, flush=True)


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


def git_executable() -> str:
    return shutil.which("git") or "git"


def command_output(
    command: Sequence[str],
    *,
    cwd: Path | None = None,
    timeout: int = 120,
    input_bytes: bytes | None = None,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[bytes]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    process = subprocess.Popen(
        list(command),
        cwd=str(cwd) if cwd else None,
        stdin=subprocess.PIPE if input_bytes is not None else None,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=merged_env,
        start_new_session=True,
    )
    try:
        output, _ = process.communicate(input=input_bytes, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        # A fetch can spawn remote-http and index-pack children. Kill the
        # owned process group, rather than leaving those children behind.
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            output, _ = process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            output, _ = process.communicate()
        raise RepairError(
            f"command timed out after {timeout}s: {' '.join(command)}"
        ) from exc
    return subprocess.CompletedProcess(command, process.returncode, output, None)


def git_bytes(
    git_dir: Path,
    args: Sequence[str],
    *,
    timeout: int = 120,
) -> bytes:
    command = [git_executable(), "--git-dir", str(git_dir), *args]
    result = command_output(command, timeout=timeout)
    if result.returncode != 0:
        output = result.stdout.decode("utf-8", "replace")[-6000:]
        raise RepairError(
            f"git command failed ({result.returncode}): "
            f"{' '.join(command)}\n{output}"
        )
    return result.stdout


def git_text(
    git_dir: Path,
    args: Sequence[str],
    *,
    timeout: int = 120,
) -> str:
    return git_bytes(git_dir, args, timeout=timeout).decode(
        "utf-8", "surrogateescape"
    )


def parse_tree(git_dir: Path) -> list[TreeEntry]:
    raw = git_bytes(git_dir, ["ls-tree", "-r", "-z", "HEAD"])
    entries: list[TreeEntry] = []
    for record in raw.split(b"\0"):
        if not record:
            continue
        try:
            header, raw_path = record.split(b"\t", 1)
            mode, kind, oid = header.decode("ascii").split()
            path = raw_path.decode("utf-8", "surrogateescape")
        except ValueError as exc:
            raise RepairError(
                f"cannot parse ls-tree record in {git_dir}: {record[:200]!r}"
            ) from exc
        entries.append(TreeEntry(mode, kind, oid, path))
    if not entries:
        raise RepairError(f"revision has no tree entries: {git_dir}")
    return entries


def local_object_ids(git_dir: Path) -> set[str]:
    """List existing objects without asking the promisor remote for anything."""
    raw = git_bytes(
        git_dir,
        ["cat-file", "--batch-all-objects", "--batch-check"],
        timeout=180,
    )
    objects: set[str] = set()
    for line in raw.splitlines():
        fields = line.decode("ascii", "replace").split()
        if fields and re.fullmatch(r"[0-9a-f]{40,64}", fields[0]):
            objects.add(fields[0])
    return objects


def select_common(entries: Iterable[TreeEntry]) -> list[TreeEntry]:
    selected = []
    for entry in entries:
        if entry.kind not in {"blob", "commit"}:
            continue
        components = entry.path.lower().split("/")
        if any(
            component.startswith("linux") or component.startswith("windows")
            for component in components
        ):
            continue
        selected.append(entry)
    return selected


def read_clang_name(source_root: Path) -> str:
    toolchains_path = source_root / "external/qemu/android/build/toolchains.json"
    if not toolchains_path.is_file():
        raise RepairError(
            f"cannot derive clang selection; missing {toolchains_path}"
        )
    try:
        data = json.loads(toolchains_path.read_text(encoding="utf-8"))
        clang_name = data["clang"]
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise RepairError(f"invalid toolchains.json: {toolchains_path}") from exc
    if not isinstance(clang_name, str) or not clang_name:
        raise RepairError(
            f"toolchains.json has no usable clang name: {toolchains_path}"
        )
    return clang_name


def select_clang(entries: Iterable[TreeEntry], clang_name: str) -> list[TreeEntry]:
    selected = []
    for entry in entries:
        if entry.kind not in {"blob", "commit"}:
            continue
        top_level = "/" not in entry.path
        in_required_clang = (
            entry.path == clang_name or entry.path.startswith(clang_name + "/")
        )
        in_binutils = entry.path == "llvm-binutils-stable" or entry.path.startswith(
            "llvm-binutils-stable/"
        )
        if top_level or in_required_clang or in_binutils:
            selected.append(entry)
    if not any(
        entry.path == clang_name or entry.path.startswith(clang_name + "/")
        for entry in selected
    ):
        raise RepairError(
            f"toolchains.json selects {clang_name!r}, but that directory is "
            "absent from the clang revision"
        )
    return selected


def select_jdk(entries: Iterable[TreeEntry]) -> list[TreeEntry]:
    selected = []
    for entry in entries:
        if entry.kind not in {"blob", "commit"}:
            continue
        components = entry.path.split("/")
        if "/" not in entry.path or any(
            component in {"mac", "mac-arm64"} for component in components
        ):
            selected.append(entry)
    if not any(
        component in {"mac", "mac-arm64"}
        for entry in selected
        for component in entry.path.split("/")
    ):
        raise RepairError("JDK revision has no mac or mac-arm64 files")
    return selected


def disk_free_gib(path: Path) -> float:
    return shutil.disk_usage(path).free / (1024**3)


def process_matches(source_root: Path) -> list[str]:
    """Find active git/repo processes operating on this source root."""
    try:
        result = subprocess.run(
            ["/bin/ps", "-axo", "pid=,ppid=,command="],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            check=False,
        )
    except OSError:
        return ["unable to inspect process table"]
    if result.returncode != 0:
        return [f"ps exited {result.returncode}"]

    source_text = str(source_root)
    current_pid = os.getpid()
    matches: list[str] = []
    for raw_line in result.stdout.splitlines():
        line = raw_line.strip()
        fields = line.split(None, 2)
        if len(fields) != 3:
            continue
        try:
            pid = int(fields[0])
        except ValueError:
            continue
        if pid == current_pid or source_text not in fields[2]:
            continue
        if re.search(
            r"(?:^|[\s/])(?:git|git-remote-https|git-remote-http|repo|"
            r"index-pack|read-tree|fetch)"
            r"(?:[\s/]|$)",
            fields[2],
            flags=re.IGNORECASE,
        ):
            matches.append(line)
    return matches


def lock_matches(source_root: Path, project_git_dirs: Iterable[Path]) -> list[str]:
    roots = [source_root / ".repo", *project_git_dirs]
    found: list[str] = []
    seen: set[Path] = set()
    for root in roots:
        try:
            root = root.resolve()
        except OSError:
            continue
        if root in seen or not root.exists():
            continue
        seen.add(root)
        for directory, subdirectories, filenames in os.walk(root, followlinks=False):
            subdirectories[:] = [
                name for name in subdirectories if name not in {".git", "__pycache__"}
            ]
            for filename in filenames:
                if filename.endswith(".lock"):
                    found.append(str(Path(directory) / filename))
    return sorted(set(found))


def ensure_safe(
    source_root: Path,
    project_git_dirs: Iterable[Path],
    reporter: Reporter,
) -> None:
    matches = process_matches(source_root)
    if matches:
        raise RepairError(
            "an owned git/repo process is active; stop it before recovery:\n"
            + "\n".join(matches)
        )
    locks = lock_matches(source_root, project_git_dirs)
    if locks:
        raise RepairError(
            "repository lock files are present; resolve them before recovery:\n"
            + "\n".join(locks)
        )
    free = disk_free_gib(source_root)
    reporter.emit(f"  disk free: {free:.2f} GiB (floor {DISK_FLOOR_GIB:.2f} GiB)")
    if free < DISK_FLOOR_GIB:
        raise RepairError(
            f"free disk space is below the {DISK_FLOOR_GIB:.0f} GiB floor: {free:.2f} GiB"
        )


def expected_git_dir(source_root: Path, project: str) -> Path:
    return source_root / ".repo" / "projects" / f"{project}.git"


def read_dot_git_target(dot_git: Path) -> Path | None:
    if dot_git.is_symlink():
        return dot_git.resolve()
    if dot_git.is_file():
        try:
            text = dot_git.read_text(encoding="utf-8").strip()
        except OSError as exc:
            raise RepairError(f"cannot read {dot_git}") from exc
        if not text.startswith("gitdir:"):
            raise RepairError(f"unrecognized .git file: {dot_git}")
        raw_target = text[len("gitdir:") :].strip()
        target = Path(raw_target)
        if not target.is_absolute():
            target = dot_git.parent / target
        return target.resolve()
    if dot_git.exists():
        raise RepairError(f"refusing to replace directory {dot_git}")
    return None


def ensure_managed_worktree(
    worktree: Path,
    git_dir: Path,
) -> None:
    if not worktree.is_dir():
        raise RepairError(f"worktree is not a directory: {worktree}")
    expected = git_dir.resolve()
    dot_git = worktree / ".git"
    existing = read_dot_git_target(dot_git)
    if existing is not None:
        if existing != expected:
            raise RepairError(
                f"refusing unowned .git at {dot_git}: {existing} != {expected}"
            )
        unexpected = [item for item in worktree.iterdir() if item.name != ".git"]
        if unexpected:
            sparse_path = git_dir / "info" / "sparse-checkout"
            if not sparse_path.is_file() or not sparse_path.read_text(
                encoding="utf-8", errors="replace"
            ).startswith(SPARSE_MARKER + "\n"):
                raise RepairError(
                    f"refusing to reuse non-empty worktree without managed "
                    f"sparse marker: {worktree}"
                )
            clean_commands = [
                ["diff", "--quiet"],
                ["diff", "--cached", "--quiet"],
                ["ls-files", "--others", "--exclude-standard"],
            ]
            for git_args in clean_commands:
                result = command_output(
                    [
                        git_executable(),
                        "--git-dir",
                        str(git_dir),
                        "--work-tree",
                        str(worktree),
                        *git_args,
                    ],
                    timeout=180,
                )
                if result.returncode != 0 or result.stdout:
                    output = result.stdout.decode("utf-8", "replace")[-4000:]
                    raise RepairError(
                        f"refusing to overwrite dirty or untracked managed "
                        f"worktree {worktree}; command {' '.join(git_args)}\n{output}"
                    )
    else:
        unexpected = [item for item in worktree.iterdir() if item.name != ".git"]
        if unexpected:
            names = ", ".join(str(item) for item in unexpected[:8])
            suffix = " ..." if len(unexpected) > 8 else ""
            raise RepairError(
                f"refusing to overwrite non-empty managed worktree {worktree}: "
                f"{names}{suffix}"
            )
        # The repo checkout owns this worktree, and no user files may be
        # overwritten while restoring its managed .git link.
        os.symlink(os.path.relpath(expected, dot_git.parent), dot_git)


def escaped_sparse_pattern(path: str) -> str:
    escaped: list[str] = ["/"]
    for character in path:
        if character in {"\\", "*", "?", "[", "]"}:
            escaped.append("\\")
        escaped.append(character)
    return "".join(escaped)


def write_sparse_config(git_dir: Path, selected: Sequence[TreeEntry]) -> tuple[Path, str]:
    sparse_path = git_dir / "info" / "sparse-checkout"
    sparse_path.parent.mkdir(parents=True, exist_ok=True)
    if sparse_path.exists():
        previous = sparse_path.read_text(encoding="utf-8", errors="replace")
        if not previous.startswith(SPARSE_MARKER + "\n"):
            raise RepairError(
                f"refusing to overwrite unowned sparse-checkout file: {sparse_path}"
            )
    patterns = sorted(
        {
            escaped_sparse_pattern(entry.path)
            for entry in selected
            if entry.kind in {"blob", "commit"}
        }
    )
    if not patterns:
        raise RepairError(f"no sparse paths selected for {git_dir}")
    sparse_path.write_text(
        SPARSE_MARKER + "\n" + "\n".join(patterns) + "\n",
        encoding="utf-8",
    )
    git_text(git_dir, ["config", "core.sparseCheckout", "true"])
    git_text(git_dir, ["config", "core.sparseCheckoutCone", "false"])
    digest = hashlib.sha256(sparse_path.read_bytes()).hexdigest()
    return sparse_path, digest


def fetch_missing(
    git_dir: Path,
    missing: Sequence[TreeEntry],
    *,
    batch_size: int,
    reporter: Reporter,
    project: str,
    source_root: Path,
    project_git_dirs: Sequence[Path],
    fetches: list[dict[str, object]],
) -> list[dict[str, object]]:
    if not missing:
        return []
    by_oid: dict[str, list[str]] = {}
    for entry in missing:
        by_oid.setdefault(entry.oid, []).append(entry.path)
    oids = list(by_oid)
    for start in range(0, len(oids), batch_size):
        batch = oids[start : start + batch_size]
        batch_number = start // batch_size + 1
        reporter.emit(
            f"  {project}: fetching blob batch {batch_number} "
            f"({len(batch)} objects, {start + len(batch)}/{len(oids)})"
        )
        ensure_safe(source_root, project_git_dirs, reporter)
        attempts: list[dict[str, object]] = []
        successful = False
        for attempt in range(1, FETCH_RETRIES + 2):
            command = [
                git_executable(),
                "--git-dir",
                str(git_dir),
                "fetch",
                "aosp",
                "--stdin",
                "--filter=blob:none",
                "--no-tags",
                "--no-write-fetch-head",
                "--recurse-submodules=no",
            ]
            environment = {
                "GIT_CONFIG_COUNT": "1",
                "GIT_CONFIG_KEY_0": "http.version",
                "GIT_CONFIG_VALUE_0": "HTTP/1.1",
                "GIT_HTTP_LOW_SPEED_LIMIT": "1",
                "GIT_HTTP_LOW_SPEED_TIME": str(FETCH_LOW_SPEED_SECONDS),
                "GIT_TERMINAL_PROMPT": "0",
            }
            input_bytes = ("\n".join(batch) + "\n").encode("ascii")
            started = time.monotonic()
            try:
                result = command_output(
                    command,
                    timeout=FETCH_TIMEOUT_SECONDS,
                    input_bytes=input_bytes,
                    env=environment,
                )
                output = result.stdout.decode("utf-8", "replace")
                status = result.returncode
            except RepairError as exc:
                output = str(exc)
                status = None
            elapsed = time.monotonic() - started
            attempt_info = {
                "attempt": attempt,
                "status": status,
                "elapsed_seconds": round(elapsed, 2),
                "output": output[-8000:],
            }
            attempts.append(attempt_info)
            if status == 0:
                current = local_object_ids(git_dir)
                remaining = [oid for oid in batch if oid not in current]
                if not remaining:
                    successful = True
                    break
                output += (
                    "\nfetch exited zero but objects remain missing: "
                    + ", ".join(remaining[:8])
                )
                attempt_info["output"] = output[-8000:]
            reporter.emit(
                f"    attempt {attempt}: status={status}, "
                f"elapsed={elapsed:.1f}s"
            )
        fetches.append(
            {
                "batch": batch_number,
                "object_count": len(batch),
                "attempts": attempts,
                "status": "ok" if successful else "failed",
            }
        )
        if not successful:
            sample = [
                {"oid": oid, "paths": by_oid[oid][:3]}
                for oid in batch[:8]
            ]
            raise RepairError(
                f"{project}: unable to fetch blob batch {batch_number}; "
                f"sample missing objects: {json.dumps(sample)}"
            )
    return fetches


def check_worktree_materialized(
    worktree: Path,
    selected: Sequence[TreeEntry],
) -> list[str]:
    missing: list[str] = []
    for entry in selected:
        if entry.kind != "blob":
            continue
        candidate = worktree / entry.path
        if not os.path.lexists(candidate):
            missing.append(entry.path)
    return missing


def project_git_dirs(source_root: Path) -> list[Path]:
    return [expected_git_dir(source_root, project) for project in PROJECTS.values()]


def inspect_project(
    project: str,
    project_path: str,
    source_root: Path,
    reporter: Reporter,
) -> tuple[Path, Path, list[TreeEntry], list[TreeEntry], dict[str, object]]:
    git_dir = expected_git_dir(source_root, project_path)
    worktree = source_root / project_path
    if not git_dir.is_dir():
        raise RepairError(f"missing managed project gitdir: {git_dir}")
    if not worktree.is_dir():
        raise RepairError(f"missing project worktree: {worktree}")
    revision = git_text(git_dir, ["rev-parse", "HEAD"]).strip()
    entries = parse_tree(git_dir)
    if project == "common":
        selected = select_common(entries)
        selection = "all tree files except path components beginning linux/windows"
    elif project == "clang":
        clang_name = read_clang_name(source_root)
        selected = select_clang(entries, clang_name)
        selection = f"top-level metadata, {clang_name}/, and llvm-binutils-stable/"
    elif project == "jdk":
        selected = select_jdk(entries)
        selection = "top-level metadata and path components mac/ or mac-arm64/"
    elif project == "qt":
        selected = [entry for entry in entries if "/" not in entry.path or
                    entry.path.startswith("darwin-aarch64-nowebengine/") or
                    (entry.path.startswith("darwin-aarch64/") and not any(
                        marker in entry.path.split("/", 1)[1].lower()
                        for marker in ("webengine", "webview")))]
        selection = "Apple Silicon non-WebEngine Qt; full-layout host tools and their non-WebEngine libraries"
    else:
        selected = entries
        selection = "complete shared source archive metadata"
    local = local_object_ids(git_dir)
    missing = [
        entry
        for entry in selected
        if entry.kind == "blob" and entry.oid not in local
    ]
    info: dict[str, object] = {
        "project": project,
        "project_path": project_path,
        "git_dir": str(git_dir),
        "worktree": str(worktree),
        "revision": revision,
        "tree_entry_count": len(entries),
        "selected_entry_count": len(selected),
        "selected_blob_count": sum(entry.kind == "blob" for entry in selected),
        "initial_missing_blob_count": len(missing),
        "initial_missing_blob_paths": [entry.path for entry in missing],
        "selection": selection,
        "selected_paths": [entry.path for entry in selected],
        "selected_path_examples": [entry.path for entry in selected[:12]],
    }
    reporter.emit(
        f"{project}: revision {revision}, {len(selected)} selected entries, "
        f"{len(missing)} missing blobs; {selection}"
    )
    return git_dir, worktree, entries, selected, info


def write_report(path: Path, report: dict[str, object]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(report, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Bounded recovery of Darwin AOSP host-tool checkout files."
    )
    parser.add_argument(
        "--source-root",
        type=Path,
        default=SOURCE_DEFAULT,
        help=f"partial AOSP source root (default: {SOURCE_DEFAULT})",
    )
    parser.add_argument(
        "--report",
        type=Path,
        default=REPORT_DEFAULT,
        help=f"JSON report path (default: {REPORT_DEFAULT})",
    )
    parser.add_argument(
        "--batch-size",
        type=int,
        choices=(32, 64),
        default=32,
        help="promisor blob batch size (default: 32)",
    )
    parser.add_argument(
        "--project", action="append", choices=tuple(PROJECTS),
        help="recover this managed project; repeat to select several (default: common, clang, jdk, qt; archive is optional legacy tooling)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="inspect revisions and missing blobs without fetching or checking out",
    )
    return parser.parse_args(argv)


def main(argv: Sequence[str]) -> int:
    args = parse_args(argv)
    source_root = args.source_root.expanduser().resolve()
    reporter = Reporter()
    started = utc_now()
    report: dict[str, object] = {
        "schema": "meomeoplayer.android-engine.checkout-repair.v1",
        "started_at": started,
        "source_root": str(source_root),
        "disk_floor_gib": DISK_FLOOR_GIB,
        "fetch_batch_size": args.batch_size,
        "fetch_timeout_seconds": FETCH_TIMEOUT_SECONDS,
        "fetch_low_speed_seconds": FETCH_LOW_SPEED_SECONDS,
        "fetch_retries": FETCH_RETRIES,
        "dry_run": args.dry_run,
        "projects": {},
        "status": "running",
    }
    try:
        if not source_root.is_dir():
            raise RepairError(f"source root does not exist: {source_root}")
        git_dirs = project_git_dirs(source_root)
        ensure_safe(source_root, git_dirs, reporter)
        project_data: list[
            tuple[str, str, Path, Path, list[TreeEntry], list[TreeEntry], dict[str, object]]
        ] = []
        selected_projects = args.project or ["common", "clang", "jdk", "qt"]
        report["selected_projects"] = selected_projects
        for project in dict.fromkeys(selected_projects):
            project_path = PROJECTS[project]
            git_dir, worktree, entries, selected, info = inspect_project(
                project, project_path, source_root, reporter
            )
            project_data.append(
                (project, project_path, git_dir, worktree, entries, selected, info)
            )
            report["projects"][project] = info

        if args.dry_run:
            report["status"] = "dry-run"
            report["finished_at"] = utc_now()
            write_report(args.report.expanduser().resolve(), report)
            reporter.emit(f"dry-run report: {args.report.expanduser().resolve()}")
            return 0

        for (
            project,
            project_path,
            git_dir,
            worktree,
            _entries,
            selected,
            info,
        ) in project_data:
            local = local_object_ids(git_dir)
            missing = [
                entry
                for entry in selected
                if entry.kind == "blob" and entry.oid not in local
            ]
            # Keep the list in the report while it is populated so a failed
            # batch retains its timeout/HTTP diagnostics in the failure JSON.
            info["fetches"] = []
            fetch_info = fetch_missing(
                git_dir,
                missing,
                batch_size=args.batch_size,
                reporter=reporter,
                project=project,
                source_root=source_root,
                project_git_dirs=git_dirs,
                fetches=info["fetches"],
            )
            info["fetches"] = fetch_info
            local_after_fetch = local_object_ids(git_dir)
            remaining = [
                entry.path
                for entry in selected
                if entry.kind == "blob" and entry.oid not in local_after_fetch
            ]
            info["remaining_missing_before_checkout"] = len(remaining)
            info["remaining_missing_paths"] = remaining
            if remaining:
                raise RepairError(
                    f"{project}: {len(remaining)} selected blobs remain missing "
                    f"after fetch; examples: {remaining[:8]}"
                )

            ensure_safe(source_root, git_dirs, reporter)
            ensure_managed_worktree(worktree, git_dir)
            sparse_path, sparse_sha256 = write_sparse_config(git_dir, selected)
            info["sparse_checkout_file"] = str(sparse_path)
            info["sparse_checkout_sha256"] = sparse_sha256
            reporter.emit(f"  {project}: materializing sparse worktree")
            command = [
                git_executable(),
                "--git-dir",
                str(git_dir),
                "--work-tree",
                str(worktree),
                "read-tree",
                "--reset",
                "-u",
                "HEAD",
            ]
            result = command_output(command, timeout=FETCH_TIMEOUT_SECONDS)
            if result.returncode != 0:
                output = result.stdout.decode("utf-8", "replace")[-8000:]
                raise RepairError(
                    f"{project}: read-tree failed ({result.returncode})\n{output}"
                )
            materialized_missing = check_worktree_materialized(worktree, selected)
            info["materialized_missing_count"] = len(materialized_missing)
            info["materialized_missing_paths"] = materialized_missing
            if materialized_missing:
                raise RepairError(
                    f"{project}: sparse checkout omitted selected files: "
                    f"{materialized_missing[:8]}"
                )
            reporter.emit(
                f"  {project}: materialized {len(selected)} selected entries; "
                f"sparse sha256 {sparse_sha256}"
            )

        report["status"] = "complete"
        report["finished_at"] = utc_now()
        write_report(args.report.expanduser().resolve(), report)
        reporter.emit(f"repair report: {args.report.expanduser().resolve()}")
        return 0
    except (OSError, RepairError, subprocess.SubprocessError) as exc:
        report["status"] = "failed"
        report["finished_at"] = utc_now()
        report["error"] = str(exc)
        try:
            write_report(args.report.expanduser().resolve(), report)
            reporter.emit(f"failure report: {args.report.expanduser().resolve()}")
        except OSError as report_error:
            reporter.emit(f"could not write failure report: {report_error}")
        print(f"repair failed: {exc}", file=sys.stderr, flush=True)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
