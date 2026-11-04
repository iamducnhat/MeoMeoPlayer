#!/usr/bin/env python3
"""Validate and optionally apply the bounded native app UI source patches.

The resource overlays alone cannot make an AOSP app compile the shared
MeoMeoUI drawable: the two upstream app modules are separate Soong projects.
This helper therefore applies a reviewed patch that materializes the exact
shared Java sources and the app-local typed-resource wrappers inside each
module. It is read-only by default and fails closed on a changed upstream
checkout, a mixed patch state, or a source-hash mismatch.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
from typing import Any

AOSP_REVISIONS = {
    "DeskClock": "862d59edb22a4dba31066ece596e87c1cbfe36d0",
    "DocumentsUI": "ca99454776b47322576e6dfb5f00cb778e3b3fd0",
}
PATCH_SHA256 = {
    "DeskClock": "1f606ea814c7f9580134ffd7dab559d790584117abfe82039d7cd58b2dfa93ff",
    "DocumentsUI": "33cda744f79b1ac939c6ec5747bdb768ef0ab730b37340ffb68240177a2777c7",
}
SHARED_UI_SHA256 = {
    "MeoMeoColorMath.java": "cd5f1be8b40ebca86765611d195feb3a67ca268448ffab839779e0d65fde412d",
    "MeoMeoContinuousCornerDrawable.java": "0d83b4b95f2f8cf55fa53c1d62147839efdfd4b738250254b8f5ca1be89cc932",
    "MeoMeoCornerGeometry.java": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
    "MeoMeoCornerPath.java": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
    "MeoMeoDensity.java": "b0449e6abe29e21da4269799a7da1e6222eeb52eb1d45b0bbd00503517071a8f",
    "MeoMeoDesignTokens.java": "8b97b0b39e53701e76a32e6f8539c259002703540c74a82f16e966e38eafd3d5",
    "MeoMeoIconMetrics.java": "7f5ad165aabb4c4437f830f2634952f9d38a6a5c0e27d3ff9a7a03fd4fe42c5c",
    "MeoMeoMotion.java": "68017508a6c260f4f7e0edd71607ad5102419f47a2046960f9ad7ef3595256ff",
}
APP_WRAPPER_FILES = {
    "DeskClock": "src/com/android/deskclock/MeoMeoAlarmActionDrawable.java",
    "DocumentsUI": "src/com/android/documentsui/MeoMeoBottomSheetDrawable.java",
}
APP_WRAPPER_SHA256 = {
    "DeskClock": "384033d43482d3ba54f826308c4a440cb9166af0641d540e471345b5922a39f2",
    "DocumentsUI": "b250a4aa259c5cc692b9432c6885d1e432ff60a0c4951c4ae937ce03c16faeab",
}
ASSET_SHA256 = {
    "clock-regular.svg": "b8c6c2899d2b9af48a55ba02ba6d7faf89b757915772dd24f5397f7b0d02aa5c",
    "folder-simple-regular.svg": "64d0a5a5a35582fc369e5723b6f4095cfa581402d070108ff328befdd29b06d7",
    "LICENSE": "b5b1f1da112d18ea2147decfd48ddc1bf2b5aeb6c265381579340e95b15a2bb2",
}
DESKCLOCK_BP_BASE_SHA256 = "afff343e9cd63d2d98f241ef0714aa286cf48b26079b2e272df550ee83fd2802"
DESKCLOCK_BP_PATCHED_SHA256 = "2a41aa4abb29777d425d5cea8300368b9d3afc7514001ce0d93ebce7b7b9a7ac"
DOCUMENTSUI_BP_SHA256 = "bd9b06e613dc4d69606c9148a3a6c4f3eb757cc90bfdb0d89b3c6892d63a65af"
PATCH_NAME = "meomeo.system-apps-ui-patches.v1"

class PatchError(RuntimeError):
    pass


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256_file(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"expected regular file: {path}")
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def require_regular(path: Path, label: str) -> bytes:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{label} is missing or is not a regular file: {path}")
    return path.read_bytes()


def run_git(project: Path, *args: str) -> str:
    try:
        output = subprocess.check_output(
            ["git", "-C", str(project), *args],
            text=True,
            stderr=subprocess.STDOUT,
        )
        # Keep git's two-column porcelain prefix intact.  In particular, a
        # worktree-only change starts with a leading space (" M path"); using
        # str.strip() here shifts the path one column to the left and turns
        # "Android.bp" into "ndroid.bp" for the caller below.
        return output.rstrip("\r\n")
    except subprocess.CalledProcessError as error:
        raise PatchError(
            f"git command failed in {project}: {' '.join(args)}\n{error.output}"
        ) from error


def porcelain_status_paths(status_lines: list[str]) -> set[str]:
    """Return paths from ``git status --short`` without losing XY columns."""
    paths = set()
    for line in status_lines:
        if not line:
            continue
        # Porcelain v1 always emits two status columns followed by a space.
        # Refuse malformed output rather than guessing and weakening the
        # unrelated-change guard.
        if len(line) < 3 or line[2] != " ":
            raise PatchError(f"malformed git status --short line: {line!r}")
        paths.add(line[3:])
    return paths


def shared_root_from(args: argparse.Namespace) -> Path:
    if args.shared_ui_root is not None:
        return args.shared_ui_root.resolve()
    return Path(__file__).resolve().parents[2] / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui"


def patch_root() -> Path:
    return Path(__file__).resolve().parent / "patches"


def assets_root() -> Path:
    return Path(__file__).resolve().parent / "assets/phosphor"


def wrappers_root() -> Path:
    return Path(__file__).resolve().parent / "wrappers"


def verify_shared_sources(shared_root: Path) -> dict[str, str]:
    if shared_root.is_symlink() or not shared_root.is_dir():
        raise PatchError(f"shared UI source root is missing or is a symlink: {shared_root}")
    actual = sorted(p.name for p in shared_root.glob("*.java") if p.is_file() and not p.is_symlink())
    expected = sorted(SHARED_UI_SHA256)
    if actual != expected:
        raise PatchError(f"shared UI Java inventory differs: expected {expected}, found {actual}")
    result = {}
    for name, expected_sha in SHARED_UI_SHA256.items():
        actual_sha = sha256_file(shared_root / name)
        if actual_sha != expected_sha:
            raise PatchError(f"shared UI hash mismatch for {name}: {actual_sha} != {expected_sha}")
        result[name] = actual_sha
    return result


def verify_assets() -> dict[str, str]:
    result = {}
    root = assets_root()
    for name, expected_sha in ASSET_SHA256.items():
        actual_sha = sha256_file(root / name)
        if actual_sha != expected_sha:
            raise PatchError(f"asset hash mismatch for {name}: {actual_sha} != {expected_sha}")
        result[name] = actual_sha
    return result


def verify_app_wrappers() -> dict[str, str]:
    result = {}
    for app, relative in APP_WRAPPER_FILES.items():
        path = wrappers_root() / app / relative
        actual_sha = sha256_file(path)
        expected_sha = APP_WRAPPER_SHA256[app]
        if actual_sha != expected_sha:
            raise PatchError(f"{app} wrapper hash mismatch: {actual_sha} != {expected_sha}")
        result[app] = actual_sha
    return result


def project_paths(aosp_root: Path, app: str) -> tuple[Path, Path]:
    project = aosp_root / "packages/apps" / app
    if project.is_symlink() or not project.is_dir():
        raise PatchError(f"AOSP {app} project is missing or is a symlink: {project}")
    return project, project / "Android.bp"


def source_destinations(app: str) -> list[Path]:
    paths = [Path("src/dev/meomeoplayer/ui") / name for name in sorted(SHARED_UI_SHA256)]
    paths.append(Path(APP_WRAPPER_FILES[app]))
    return paths


def expected_source_hashes(app: str) -> dict[Path, str]:
    expected = {
        Path("src/dev/meomeoplayer/ui") / name: digest
        for name, digest in SHARED_UI_SHA256.items()
    }
    expected[Path(APP_WRAPPER_FILES[app])] = APP_WRAPPER_SHA256[app]
    return expected


def expected_status_paths(app: str) -> set[str]:
    paths = {path.as_posix() for path in source_destinations(app)}
    if app == "DeskClock":
        paths.add("Android.bp")
    return paths


def validate_project_state(aosp_root: Path, app: str, patch: Path, shared_root: Path) -> dict[str, Any]:
    project, bp = project_paths(aosp_root, app)
    revision = run_git(project, "rev-parse", "HEAD")
    if revision != AOSP_REVISIONS[app]:
        raise PatchError(f"{app} revision mismatch: {revision} != {AOSP_REVISIONS[app]}")
    patch_sha = sha256_file(patch)
    if patch_sha != PATCH_SHA256[app]:
        raise PatchError(f"{app} patch hash mismatch: {patch_sha} != {PATCH_SHA256[app]}")
    bp_sha = sha256_file(bp)
    if app == "DeskClock":
        if bp_sha not in (DESKCLOCK_BP_BASE_SHA256, DESKCLOCK_BP_PATCHED_SHA256):
            raise PatchError(f"DeskClock Android.bp differs from pinned states: {bp_sha}")
    elif bp_sha != DOCUMENTSUI_BP_SHA256:
        raise PatchError(f"DocumentsUI Android.bp was modified: {bp_sha}")

    destinations = source_destinations(app)
    present = []
    source_hashes = {}
    for relative in destinations:
        path = project / relative
        if path.is_symlink():
            raise PatchError(f"{app} app UI source destination is a symlink: {path}")
        if path.exists():
            if not path.is_file():
                raise PatchError(f"{app} app UI source destination is not a file: {path}")
            present.append(relative)
            source_hashes[relative.as_posix()] = sha256_file(path)
    if present and len(present) != len(destinations):
        raise PatchError(f"{app} app UI patch is partially applied")
    source_state = "applied" if len(present) == len(destinations) else "base"
    expected_bp_state = "patched" if app == "DeskClock" and bp_sha == DESKCLOCK_BP_PATCHED_SHA256 else "base"
    if app == "DeskClock" and source_state != ("applied" if expected_bp_state == "patched" else "base"):
        raise PatchError(f"DeskClock source/Android.bp patch state is mixed: source={source_state}, bp={expected_bp_state}")
    status_lines = [
        line
        for line in run_git(project, "status", "--short", "--untracked-files=all").splitlines()
        if line
    ]
    status_paths = porcelain_status_paths(status_lines)
    allowed_status = expected_status_paths(app)
    if source_state == "base" and expected_bp_state == "base" and status_lines:
        raise PatchError(f"{app} has unrelated dirty source before patch: {status_lines}")
    if source_state == "applied":
        unexpected = status_paths - allowed_status
        if unexpected:
            raise PatchError(f"{app} has unrelated changes beside the exact patch: {sorted(unexpected)}")
        for relative in destinations:
            path = project / relative
            expected_sha = expected_source_hashes(app)[relative]
            if sha256_file(path) != expected_sha:
                raise PatchError(f"{app} applied source differs from shared UI: {relative}")

    return {
        "project": str(project),
        "revision": revision,
        "patch": str(patch),
        "patch_sha256": patch_sha,
        "android_bp_sha256": bp_sha,
        "source_state": source_state,
        "android_bp_state": expected_bp_state,
        "status_lines": status_lines,
        "source_hashes": source_hashes,
    }


def extract_git_archive(project: Path, destination: Path) -> None:
    archive = subprocess.Popen(["git", "-C", str(project), "archive", "HEAD"], stdout=subprocess.PIPE)
    try:
        if archive.stdout is None:
            raise PatchError("git archive did not expose stdout")
        with tarfile.open(fileobj=archive.stdout, mode="r|*") as tar:
            for member in tar:
                name = Path(member.name)
                if name.is_absolute() or ".." in name.parts or member.issym() or member.islnk():
                    raise PatchError(f"unsafe git archive member: {member.name}")
                tar.extract(member, path=destination)
        archive.stdout.close()
        code = archive.wait()
    finally:
        if archive.poll() is None:
            archive.kill()
    if code != 0:
        raise PatchError(f"git archive failed for {project}: exit {code}")


def validate_patch_payload(project: Path, app: str, patch: Path, shared_root: Path) -> None:
    with tempfile.TemporaryDirectory(prefix=f"meomeo-{app.lower()}-patch-check-") as temporary:
        fixture = Path(temporary)
        extract_git_archive(project, fixture)
        check = subprocess.run(
            ["git", "apply", "--check", "--whitespace=error", str(patch)],
            cwd=fixture,
            text=True,
            capture_output=True,
        )
        if check.returncode != 0:
            raise PatchError(f"{app} patch does not apply cleanly to HEAD:\n{check.stdout}{check.stderr}")
        apply = subprocess.run(
            ["git", "apply", "--whitespace=error", str(patch)],
            cwd=fixture,
            text=True,
            capture_output=True,
        )
        if apply.returncode != 0:
            raise PatchError(f"{app} patch application failed in fixture:\n{apply.stdout}{apply.stderr}")
        for relative, expected_sha in expected_source_hashes(app).items():
            path = fixture / relative
            actual_sha = sha256_file(path)
            if actual_sha != expected_sha:
                raise PatchError(f"{app} patch payload changed {relative}: {actual_sha} != {expected_sha}")
            if relative.parts[:3] == ("src", "dev", "meomeoplayer"):
                expected_bytes = (shared_root / relative.name).read_bytes()
            else:
                expected_bytes = (wrappers_root() / app / APP_WRAPPER_FILES[app]).read_bytes()
            if path.read_bytes() != expected_bytes:
                raise PatchError(f"{app} patch payload does not match the pinned local source: {relative}")
        if app == "DeskClock":
            patched_bp = sha256_file(fixture / "Android.bp")
            if patched_bp != DESKCLOCK_BP_PATCHED_SHA256:
                raise PatchError(f"DeskClock patch produced unexpected Android.bp: {patched_bp}")


def apply_patch(project: Path, patch: Path) -> None:
    check = subprocess.run(
        ["git", "-C", str(project), "apply", "--check", "--whitespace=error", str(patch)],
        text=True,
        capture_output=True,
    )
    if check.returncode != 0:
        raise PatchError(f"patch check failed before apply:\n{check.stdout}{check.stderr}")
    result = subprocess.run(
        ["git", "-C", str(project), "apply", "--whitespace=error", str(patch)],
        text=True,
        capture_output=True,
    )
    if result.returncode != 0:
        raise PatchError(f"patch apply failed:\n{result.stdout}{result.stderr}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--shared-ui-root", type=Path)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args(argv)
    try:
        aosp_root = args.aosp_root.resolve()
        if aosp_root.is_symlink() or not aosp_root.is_dir():
            raise PatchError(f"AOSP root is missing or is a symlink: {aosp_root}")
        shared_root = shared_root_from(args)
        shared_hashes = verify_shared_sources(shared_root)
        wrapper_hashes = verify_app_wrappers()
        asset_hashes = verify_assets()
        states = {}
        for app in ("DeskClock", "DocumentsUI"):
            patch = patch_root() / ("deskclock-meomeoui.patch" if app == "DeskClock" else "documentsui-meomeoui.patch")
            project, _ = project_paths(aosp_root, app)
            states[app] = validate_project_state(aosp_root, app, patch, shared_root)
            validate_patch_payload(project, app, patch, shared_root)
        if args.apply:
            for app in ("DeskClock", "DocumentsUI"):
                state = states[app]
                if state["source_state"] == "base":
                    apply_patch(Path(state["project"]), Path(state["patch"]))
            states = {
                app: validate_project_state(aosp_root, app, patch_root() / ("deskclock-meomeoui.patch" if app == "DeskClock" else "documentsui-meomeoui.patch"), shared_root)
                for app in ("DeskClock", "DocumentsUI")
            }
        payload = {
            "schema": PATCH_NAME,
            "mode": "apply" if args.apply else "check",
            "aosp_root": str(aosp_root),
            "shared_ui_root": str(shared_root),
            "shared_ui_sha256": shared_hashes,
            "app_wrapper_sha256": wrapper_hashes,
            "phosphor_assets": asset_hashes,
            "projects": states,
            "source_only": True,
            "runtime_verified": False,
        }
        if args.report:
            report = args.report.resolve()
            if report.is_symlink() or (report.exists() and not report.is_file()):
                raise PatchError(f"report path is not a regular file: {report}")
            report.parent.mkdir(parents=True, exist_ok=True)
            report.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 0
    except (OSError, PatchError, subprocess.SubprocessError, tarfile.TarError) as error:
        print(f"apply-system-apps-ui-patches: error: {error}", file=os.sys.stderr)
        return 2

if __name__ == "__main__":
    raise SystemExit(main())
