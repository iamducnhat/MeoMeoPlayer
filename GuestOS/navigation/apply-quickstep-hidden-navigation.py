#!/usr/bin/env python3
"""Apply the pinned MeoMeo Quickstep hidden-navigation source guard.

The product owns a physical Back/Home/Recent control strip in the macOS
player. The guest framework therefore sets config_showNavigationBar to false.
This helper keeps Quickstep's swipe-up InputMonitor from claiming the bottom
edge in that product configuration while leaving its Overview IPC, key-driven
Recents, and all navigation-bar-present behavior untouched.

This is a source contract helper. It deliberately refuses an unknown AOSP
revision or a partially modified source file and is safe to run repeatedly.
It does not claim that the resulting image has booted or that runtime input
behavior has been verified.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


AOSP_TAG = "android-16.0.0_r4"
LAUNCHER_PROJECT = Path("packages/apps/Launcher3")
LAUNCHER_PROJECT_TAG_OBJECT = "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e"
# repo checks out the peeled commit behind the annotated r4 tag.
LAUNCHER_PROJECT_REVISION = "bbd0e27be08cf2f957b62f5af95669b3203b92a0"
SOURCE_RELATIVE = Path(
    "quickstep/src/com/android/quickstep/TouchInteractionService.java"
)
SOURCE_BLOB_SHA1 = "1cebd811f9dbc34bfacaf694232b3b6d40a709b8"
SOURCE_BEFORE_SHA256 = (
    "326eb47a64d92b5c394e03962220b41545026c9bf04a8eb0a4946f0190102a1b"
)
SOURCE_AFTER_SHA256 = (
    "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
)
PATCH_RELATIVE = Path("GuestOS/navigation/quickstep-hidden-navigation.patch")
PATCH_SHA256 = (
    "bc1d3e7cef950566150cc84de250329450afb67816ff052a5c4231513c6129e5"
)
REPORT_SCHEMA = "meomeoplayer.quickstep-hidden-navigation-patch.v1"


class PatchError(RuntimeError):
    """Raised when the pinned source contract cannot be applied safely."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def run_git(project: Path, *arguments: str) -> str:
    try:
        result = subprocess.run(
            ["git", "-C", str(project), *arguments],
            check=True,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        output = getattr(error, "stdout", "") or ""
        raise PatchError(
            f"git {' '.join(arguments)} failed for {project}: {output.strip() or error}"
        ) from error
    return result.stdout.strip()


def require_regular(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{description} is missing or symlinked: {path}")


def require_directory(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_dir():
        raise PatchError(f"{description} is missing or symlinked: {path}")


def patch_command(root: Path, patch_path: Path, *, dry_run: bool) -> None:
    command = [
        "patch",
        "--batch",
        "--forward",
        "--fuzz=0",
        "--no-backup-if-mismatch",
        "-p1",
        "-d",
        str(root),
    ]
    if dry_run:
        command.append("--dry-run")
    try:
        result = subprocess.run(
            command,
            input=patch_path.read_bytes(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
    except OSError as error:
        raise PatchError(f"could not execute patch: {error}") from error
    if result.returncode != 0:
        output = result.stdout.decode("utf-8", "replace").strip()
        phase = "dry-run" if dry_run else "application"
        raise PatchError(f"Quickstep patch {phase} failed: {output[-4000:]}")


def write_report(report_path: Path, record: dict[str, object]) -> None:
    if report_path.is_symlink():
        raise PatchError(f"refusing a symlink as the patch report: {report_path}")
    report_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w",
        encoding="utf-8",
        dir=report_path.parent,
        prefix=f".{report_path.name}.",
        delete=False,
    ) as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, report_path)


def apply_patch(aosp_root: Path, report_path: Path) -> dict[str, object]:
    require_directory(aosp_root, "AOSP root")
    launcher_root = aosp_root / LAUNCHER_PROJECT
    require_directory(launcher_root, "Launcher3 project")

    top_level = Path(run_git(launcher_root, "rev-parse", "--show-toplevel")).resolve()
    if top_level != launcher_root.resolve():
        raise PatchError(
            f"Launcher3 git root escaped the selected AOSP checkout: {top_level}"
        )

    revision = run_git(launcher_root, "rev-parse", "HEAD")
    if revision != LAUNCHER_PROJECT_REVISION:
        raise PatchError(
            "Launcher3 revision drifted: "
            f"observed {revision}, expected {LAUNCHER_PROJECT_REVISION} ({AOSP_TAG})"
        )

    source_path = launcher_root / SOURCE_RELATIVE
    require_regular(source_path, "Quickstep source")
    patch_path = aosp_root / PATCH_RELATIVE
    # The source patch lives in the product checkout, while this helper runs
    # against a separate AOSP checkout. Resolve it from this file's location
    # when the normal repository layout is used.
    if not patch_path.is_file() or patch_path.is_symlink():
        patch_path = Path(__file__).resolve().parents[2] / PATCH_RELATIVE
    require_regular(patch_path, "Quickstep source patch")
    observed_patch_sha256 = sha256_bytes(patch_path.read_bytes())
    if observed_patch_sha256 != PATCH_SHA256:
        raise PatchError(
            "Quickstep source patch hash changed: "
            f"{observed_patch_sha256}, expected {PATCH_SHA256}"
        )

    observed_blob_sha1 = run_git(launcher_root, "rev-parse", f"HEAD:{SOURCE_RELATIVE}")
    if observed_blob_sha1 != SOURCE_BLOB_SHA1:
        raise PatchError(
            "Quickstep baseline blob drifted: "
            f"{observed_blob_sha1}, expected {SOURCE_BLOB_SHA1}"
        )

    source_before = source_path.read_bytes()
    observed_source_sha256 = sha256_bytes(source_before)
    if observed_source_sha256 == SOURCE_BEFORE_SHA256:
        status = "applied"
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
    elif observed_source_sha256 == SOURCE_AFTER_SHA256:
        status = "already_applied"
    else:
        raise PatchError(
            "Quickstep source has an unknown working-tree state: "
            f"{observed_source_sha256}; expected the reviewed before/after hash"
        )

    observed_after_sha256 = sha256_bytes(source_path.read_bytes())
    if observed_after_sha256 != SOURCE_AFTER_SHA256:
        raise PatchError(
            "Quickstep source hash after patch does not match the reviewed result: "
            f"{observed_after_sha256}, expected {SOURCE_AFTER_SHA256}"
        )

    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(LAUNCHER_PROJECT),
        "source_project_revision": revision,
        "source_project_tag_object": LAUNCHER_PROJECT_TAG_OBJECT,
        "source_file": str(LAUNCHER_PROJECT / SOURCE_RELATIVE),
        "source_blob_sha1": SOURCE_BLOB_SHA1,
        "source_before_sha256": SOURCE_BEFORE_SHA256,
        "source_after_sha256": SOURCE_AFTER_SHA256,
        "patch": {
            "path": str(PATCH_RELATIVE),
            "sha256": PATCH_SHA256,
        },
        "runtime_verified": False,
    }
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Apply the pinned MeoMeo Quickstep hidden-navigation guard."
    )
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    args = parser.parse_args()
    try:
        record = apply_patch(args.aosp_root.resolve(), args.report)
    except PatchError as error:
        raise SystemExit(f"quickstep-hidden-navigation: error: {error}") from error
    print(f"status={record['status']}")
    print(f"source_revision={record['source_project_revision']}")
    print(f"source_after_sha256={record['source_after_sha256']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
