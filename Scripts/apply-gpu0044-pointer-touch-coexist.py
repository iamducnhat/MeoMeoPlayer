#!/usr/bin/env python3
"""Check or explicitly apply the candidate GPU0044 mixed-input patch.

The patch is deliberately separate from the managed runtime workaround.  The
normal engine checkout is never changed by this helper's default read-only
mode.  ``--apply`` is an explicit caller-owned operation and requires the
exact pinned QEMU preimage before running Git's whitespace checks.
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


SCHEMA = "meomeoplayer.android-engine.gpu0044-pointer-touch-coexist.v1"
BASELINE_COMMIT = "f0c183f1cc7456ecd6f3607f2f47893768ae4334"
PROJECT_RELATIVE = Path("external/qemu")
TARGET_RELATIVE = Path("android-qemu2-glue/main.cpp")
PATCH_RELATIVE = Path(
    "NativeRuntime/AndroidEngine/patches/new0044-pointer-touch-coexist.patch"
)
PROVENANCE_RELATIVE = Path(
    "NativeRuntime/AndroidEngine/patches/new0044-pointer-touch-coexist.provenance.json"
)
HEX64 = re.compile(r"^[0-9a-f]{64}$")


class ContractError(RuntimeError):
    """The candidate source or its proof metadata violates the contract."""


def repo_root() -> Path:
    return Path(__file__).resolve().parents[1]


def regular(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise ContractError(f"{label} must be a non-symlink regular file: {path}")


def digest(path: Path) -> str:
    regular(path, "digest input")
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def run_git(root: Path, *args: str, capture: bool = False) -> str:
    command = ["/usr/bin/git", "-C", str(root), *args]
    result = subprocess.run(
        command,
        check=False,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip() if capture else ""
        rendered = " ".join(command)
        raise ContractError(f"git command failed ({result.returncode}): {rendered} {detail}")
    return result.stdout.strip() if capture else ""


def load_contract(path: Path) -> dict[str, Any]:
    regular(path, "provenance")
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ContractError(f"could not read provenance: {path}") from exc
    if not isinstance(record, dict) or record.get("schema") != SCHEMA:
        raise ContractError(f"unexpected provenance schema in {path}")
    if record.get("candidate") != "GPU0044":
        raise ContractError("provenance candidate is not GPU0044")
    if record.get("scope_status") != "prepared_not_applied":
        raise ContractError("GPU0044 provenance must remain prepared_not_applied")
    if record.get("target_project") != "external/qemu":
        raise ContractError("provenance target project is not external/qemu")
    source = record.get("source_checkout")
    if not isinstance(source, dict) or source.get("baseline_commit") != BASELINE_COMMIT:
        raise ContractError("provenance baseline commit is outside the pinned QEMU revision")
    if source.get("target") != TARGET_RELATIVE.as_posix():
        raise ContractError("provenance target does not match main.cpp")
    entries = record.get("files")
    if not isinstance(entries, list) or len(entries) != 1 or not isinstance(entries[0], dict):
        raise ContractError("provenance must contain exactly one target file")
    entry = entries[0]
    if entry.get("path") != TARGET_RELATIVE.as_posix():
        raise ContractError("provenance target path is not android-qemu2-glue/main.cpp")
    for key in ("preimage_sha256", "postimage_sha256"):
        value = entry.get(key)
        if not isinstance(value, str) or not HEX64.fullmatch(value):
            raise ContractError(f"invalid {key} in provenance")
    for key in ("preimage_size_bytes", "postimage_size_bytes"):
        if not isinstance(entry.get(key), int) or entry[key] <= 0:
            raise ContractError(f"invalid {key} in provenance")
    patch_sha = record.get("patch_sha256")
    if not isinstance(patch_sha, str) or not HEX64.fullmatch(patch_sha):
        raise ContractError("provenance has no valid patch_sha256")
    contract = record.get("input_contract")
    if not isinstance(contract, dict):
        raise ContractError("provenance has no input contract")
    if contract.get("touch_device_count") != 11 or contract.get("touch_id_range") != [1, 11]:
        raise ContractError("provenance does not bind the eleven-device contract")
    if contract.get("tablet_branch_unchanged") is not True:
        raise ContractError("GPU0044 must leave the Tablet branch unchanged")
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
    if paths != {TARGET_RELATIVE.as_posix()}:
        raise ContractError(f"patch must target exactly {TARGET_RELATIVE}: {sorted(paths)}")
    return paths


def validate_patch_metadata(patch: Path, record: dict[str, Any]) -> None:
    expected = record["patch_sha256"]
    actual = digest(patch)
    if actual != expected:
        raise ContractError(f"patch SHA-256 mismatch: expected {expected}, got {actual}")
    patch_paths(patch)


def target_path(qemu_root: Path) -> Path:
    return qemu_root / TARGET_RELATIVE


def classify_state(qemu_root: Path, entry: dict[str, Any]) -> str:
    path = target_path(qemu_root)
    if path.is_symlink() or not path.is_file():
        return "unknown"
    actual = digest(path)
    if actual == entry["preimage_sha256"] and path.stat().st_size == entry["preimage_size_bytes"]:
        return "preimage"
    if actual == entry["postimage_sha256"] and path.stat().st_size == entry["postimage_size_bytes"]:
        return "postimage"
    return "unknown"


def verify_git_state(qemu_root: Path, patch: Path, state: str) -> None:
    if state == "preimage":
        run_git(qemu_root, "apply", "--check", "--whitespace=error", "-p1", str(patch))
    elif state == "postimage":
        run_git(qemu_root, "apply", "--reverse", "--check", "--whitespace=error", "-p1", str(patch))
    else:
        raise ContractError(f"cannot run Git verification for source state {state}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--qemu-root",
        "--source-root",
        dest="qemu_root",
        type=Path,
        required=True,
        help="QEMU Git worktree containing android-qemu2-glue/main.cpp",
    )
    parser.add_argument("--patch", type=Path, default=repo_root() / PATCH_RELATIVE)
    parser.add_argument(
        "--provenance", type=Path, default=repo_root() / PROVENANCE_RELATIVE
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="read-only validation (default)")
    mode.add_argument("--apply", action="store_true", help="apply only an exact preimage")
    args = parser.parse_args()

    qemu_root = args.qemu_root.expanduser().resolve()
    patch = args.patch.expanduser().resolve()
    provenance = args.provenance.expanduser().resolve()
    if not qemu_root.is_dir() or qemu_root.is_symlink():
        raise ContractError(f"QEMU root is not a directory: {qemu_root}")
    if not (qemu_root / ".git").exists():
        raise ContractError(f"QEMU root is not a Git worktree: {qemu_root}")
    record = load_contract(provenance)
    validate_patch_metadata(patch, record)
    actual_commit = run_git(qemu_root, "rev-parse", "HEAD", capture=True)
    if actual_commit != BASELINE_COMMIT:
        raise ContractError(
            f"QEMU checkout is outside the reviewed baseline: expected {BASELINE_COMMIT}, got {actual_commit}"
        )
    entry = record["files"][0]
    state = classify_state(qemu_root, entry)
    if state == "unknown":
        raise ContractError("main.cpp is neither the exact GPU0044 preimage nor postimage")
    if args.apply:
        if state != "preimage":
            raise ContractError(f"--apply requires the exact preimage; current state is {state}")
        verify_git_state(qemu_root, patch, state)
        run_git(qemu_root, "apply", "--whitespace=error", "-p1", str(patch))
        state = classify_state(qemu_root, entry)
        if state != "postimage":
            raise ContractError(f"post-apply inventory did not match: state={state}")
        verify_git_state(qemu_root, patch, state)
        print("GPU0044 pointer/touch coexistence patch applied and postimage verified")
    else:
        verify_git_state(qemu_root, patch, state)
        print(f"GPU0044 pointer/touch coexistence patch check passed: state={state}")
    print(f"QEMU commit: {actual_commit}")
    print(f"main.cpp SHA-256: {digest(target_path(qemu_root))}")
    print(f"patch SHA-256: {record['patch_sha256']}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ContractError as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(2)
