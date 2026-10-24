#!/usr/bin/env python3
"""Check or explicitly apply the hash-bound GPU0042 gfxstream patch.

The normal Android Engine build does not call this helper.  It is a small
candidate application boundary: ``--check`` is read-only and accepts either
the exact preimage (forward patch available) or the exact postimage (already
applied).  ``--apply`` requires the preimage, runs Git's whitespace/error
checks, applies the patch once, then verifies every recorded postimage hash.
The source checkout and the candidate build remain caller-owned.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Any


SCHEMA = "meomeoplayer.android-engine.gfxstream-current-frame.v1"
BASELINE_COMMIT = "04d0287b04f72d908c621a919fa2ea5c563b1a66"
PROJECT = "hardware/google/gfxstream"
HEX64 = re.compile(r"^[0-9a-f]{64}$")
PATCH_RELATIVE = Path("NativeRuntime/AndroidEngine/patches/new0042-iosurface-request-current.patch")
PROVENANCE_RELATIVE = Path(
    "NativeRuntime/AndroidEngine/patches/new0042-iosurface-request-current.provenance.json"
)


class ContractError(RuntimeError):
    """The candidate source does not satisfy the application contract."""


def regular(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise ContractError(f"{label} must be a regular file: {path}")


def digest(path: Path) -> str:
    regular(path, "digest input")
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def run_git(project_root: Path, *args: str, capture: bool = False) -> str:
    command = ["/usr/bin/git", "-C", str(project_root), *args]
    result = subprocess.run(
        command,
        check=False,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )
    if result.returncode != 0:
        rendered = " ".join(command)
        detail = (result.stderr or result.stdout or "").strip() if capture else ""
        raise ContractError(f"git command failed ({result.returncode}): {rendered} {detail}")
    return result.stdout.strip() if capture else ""


def repo_root() -> Path:
    return Path(__file__).resolve().parents[1]


def load_contract(path: Path) -> dict[str, Any]:
    regular(path, "provenance")
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ContractError(f"could not read provenance: {path}") from exc
    if not isinstance(record, dict) or record.get("schema") != SCHEMA:
        raise ContractError(f"unexpected provenance schema in {path}")
    if record.get("candidate") != "GPU0042":
        raise ContractError("provenance candidate is not GPU0042")
    if record.get("scope_status") != "prepared_not_applied":
        raise ContractError(
            "GPU0042 provenance must remain prepared_not_applied; "
            f"got {record.get('scope_status')!r}"
        )
    if record.get("target_project") != PROJECT:
        raise ContractError("provenance target project is not hardware/google/gfxstream")
    baseline = record.get("source_checkout", {}).get("baseline_commit")
    if baseline != BASELINE_COMMIT:
        raise ContractError("provenance baseline commit is outside the pinned candidate revision")
    files = record.get("files")
    if not isinstance(files, list) or not files:
        raise ContractError("provenance has no target file inventory")
    seen: set[str] = set()
    for entry in files:
        if not isinstance(entry, dict):
            raise ContractError("provenance file entry is not an object")
        relative = entry.get("path")
        if not isinstance(relative, str) or not relative or relative in seen:
            raise ContractError("provenance has duplicate or invalid target paths")
        relative_path = Path(relative)
        if relative_path.is_absolute() or ".." in relative_path.parts:
            raise ContractError(f"provenance target escapes the gfxstream project: {relative}")
        if not relative.startswith("host/"):
            raise ContractError(f"provenance target is outside the host patch scope: {relative}")
        seen.add(relative)
        for key in ("preimage_sha256", "postimage_sha256"):
            value = entry.get(key)
            if not isinstance(value, str) or not HEX64.fullmatch(value):
                raise ContractError(f"invalid {key} for {relative}")
        if not isinstance(entry.get("preimage_present"), bool):
            raise ContractError(f"missing preimage_present for {relative}")
    return record


def patch_paths(patch: Path) -> set[str]:
    regular(patch, "patch")
    lines = patch.read_text(encoding="utf-8").splitlines()
    paths: set[str] = set()
    index = 0
    while index < len(lines):
        line = lines[index]
        if not line.startswith("--- a/"):
            index += 1
            continue
        if index + 1 >= len(lines) or not lines[index + 1].startswith("+++ b/"):
            raise ContractError("malformed unified-diff file header")
        old = line[6:].split("\t", 1)[0]
        new = lines[index + 1][6:].split("\t", 1)[0]
        if old != new:
            raise ContractError(f"path-changing patch is outside this contract: {old} -> {new}")
        paths.add(old)
        index += 2
    if not paths:
        raise ContractError("patch has no file headers")
    return paths


def validate_patch_metadata(repo: Path, patch: Path, record: dict[str, Any]) -> list[dict[str, Any]]:
    expected_patch = record.get("patch_sha256")
    if not isinstance(expected_patch, str) or not HEX64.fullmatch(expected_patch):
        raise ContractError("provenance has no valid patch_sha256")
    actual_patch = digest(patch)
    if actual_patch != expected_patch:
        raise ContractError(f"patch SHA-256 mismatch: expected {expected_patch}, got {actual_patch}")
    listed = record["files"]
    metadata_paths = {entry["path"] for entry in listed}
    if patch_paths(patch) != metadata_paths:
        raise ContractError(
            "patch paths do not match provenance inventory: "
            f"patch={sorted(patch_paths(patch))}, metadata={sorted(metadata_paths)}"
        )
    project_root = repo / PROJECT
    for entry in listed:
        path = project_root / entry["path"]
        # A target may be absent in the preimage and present in the verified
        # postimage.  Defer that state distinction to classify_state; reject
        # only symlinks or other special files in either state.
        if path.is_symlink() or (path.exists() and not path.is_file()):
            raise ContractError(f"target is symlinked or not a regular file: {path}")
    return listed


def classify_state(repo: Path, entries: list[dict[str, Any]]) -> str:
    project_root = repo / PROJECT
    forward = True
    applied = True
    for entry in entries:
        path = project_root / entry["path"]
        exists_regular = path.is_file() and not path.is_symlink()
        if entry["preimage_present"]:
            if not exists_regular or digest(path) != entry["preimage_sha256"]:
                forward = False
        else:
            if path.exists() or path.is_symlink():
                forward = False
        if not exists_regular or digest(path) != entry["postimage_sha256"]:
            applied = False
    if forward and not applied:
        return "preimage"
    if applied and not forward:
        return "postimage"
    if forward and applied:
        raise ContractError("preimage and postimage hashes are unexpectedly identical")
    return "unknown"


def verify_git_state(project_root: Path, patch: Path, state: str) -> None:
    if state == "preimage":
        run_git(project_root, "apply", "--check", "--whitespace=error", "-p1", str(patch))
    elif state == "postimage":
        run_git(project_root, "apply", "--reverse", "--check", "--whitespace=error", "-p1", str(patch))
    else:
        raise ContractError(f"cannot run Git verification for source state {state}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, required=True,
                        help="gfxstream project parent containing hardware/google/gfxstream")
    parser.add_argument("--patch", type=Path,
                        default=repo_root() / PATCH_RELATIVE)
    parser.add_argument("--provenance", type=Path,
                        default=repo_root() / PROVENANCE_RELATIVE)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="read-only validation (default)")
    mode.add_argument("--apply", action="store_true", help="apply only an exact preimage")
    args = parser.parse_args()

    repo = args.source_root.expanduser().resolve()
    patch = args.patch.expanduser().resolve()
    provenance = args.provenance.expanduser().resolve()
    project_root = repo / PROJECT
    if not project_root.is_dir() or project_root.is_symlink():
        raise ContractError(f"gfxstream project root is not a directory: {project_root}")
    if not (project_root / ".git").exists() and not (repo / ".git").exists():
        raise ContractError(f"gfxstream source is not a Git worktree: {project_root}")
    record = load_contract(provenance)
    entries = validate_patch_metadata(repo, patch, record)
    actual_commit = run_git(project_root, "rev-parse", "HEAD", capture=True)
    if actual_commit != BASELINE_COMMIT:
        raise ContractError(
            f"gfxstream checkout commit is outside the reviewed baseline: "
            f"expected {BASELINE_COMMIT}, got {actual_commit}"
        )
    state = classify_state(repo, entries)
    if state == "unknown":
        raise ContractError("target files are neither the exact GPU0042 preimage nor postimage")
    patch_for_git = patch
    if args.apply:
        if state != "preimage":
            raise ContractError(f"--apply requires the exact preimage; current state is {state}")
        verify_git_state(project_root, patch_for_git, state)
        run_git(project_root, "apply", "--whitespace=error", "-p1", str(patch_for_git))
        state = classify_state(repo, entries)
        if state != "postimage":
            raise ContractError(f"post-apply inventory did not match: state={state}")
        verify_git_state(project_root, patch_for_git, state)
        print("GPU0042 request-current patch applied and postimage verified")
    else:
        verify_git_state(project_root, patch_for_git, state)
        print(f"GPU0042 request-current patch check passed: state={state}")
    print(f"gfxstream commit: {actual_commit}")
    print(f"patch SHA-256: {record['patch_sha256']}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ContractError as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(2)
