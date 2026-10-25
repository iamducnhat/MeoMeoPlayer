#!/usr/bin/env python3
"""Apply the pinned Android 16 r4 compact notification-width patch.

The stock Android 16 r4 landscape path sizes the notification stack to the
width of two QS tiles.  The product's compact 400x225dp landscape profile
uses the existing ``config_skinnyNotifsInLandscape`` resource as the policy
switch; the source patch makes ``false`` select the normal minimum side
padding.  The overlay sets that resource only for compact landscape and
explicitly restores the r4 value for regular and tablet qualifiers.

This helper accepts one exact AOSP source revision and one exact source
before/after pair.  It applies with zero fuzz, is idempotent only at the
recorded after-state, and writes a source-application receipt.  It does not
claim that an image was built, booted, rendered, or accessibility-tested.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import re


AOSP_TAG = "android-16.0.0_r4"
SYSTEMUI_PROJECT = Path("frameworks/base")
SYSTEMUI_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-width.patch"
)
PATCH_SHA256 = "db33a18839382a23a8f24849de8e25a9996575c9f46932924086d1a3017af0ab"
REPORT_SCHEMA = "meomeoplayer.android16-systemui-compact-notification-width-patch.v1"
SOURCE_FILE = Path(
    "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
    "NotificationStackScrollLayout.java"
)
SOURCE_BLOB_SHA1 = "8ce2b5f637a1810c46e8f54b30d3a1d611ca1293"
SOURCE_BEFORE_SHA256 = "a214a9c99ddcaf19d89933b145225cc57f843eeed4139455563eee6f25268970"
SOURCE_AFTER_SHA256 = "2d639edb9b8639238c27da11e204647329b8d89df0f00c2d9b81fdc020812cda"


class PatchError(RuntimeError):
    """Raised when the pinned notification-width source contract fails."""


_HUNK_HEADER = re.compile(
    r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(?: .*)?$"
)


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def require_regular(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{description} is missing or symlinked: {path}")


def require_directory(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_dir():
        raise PatchError(f"{description} is missing or symlinked: {path}")


def validate_unified_patch_hunks(patch_path: Path) -> None:
    """Reject malformed hunk counts before platform-specific patch parsing."""
    try:
        lines = patch_path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as error:
        raise PatchError(f"could not read notification-width patch for hunk validation: {error}") from error

    active: tuple[int, int, int, int] | None = None
    old_seen = new_seen = 0
    hunk_count = 0

    def finish_hunk() -> None:
        if active is None:
            return
        old_expected, new_expected = active[1], active[3]
        if (old_seen, new_seen) != (old_expected, new_expected):
            raise PatchError(
                "notification-width patch hunk line count mismatch: "
                f"header expects old={old_expected}, new={new_expected}; "
                f"body has old={old_seen}, new={new_seen}"
            )

    for line in lines:
        if line.startswith("@@"):
            finish_hunk()
            match = _HUNK_HEADER.fullmatch(line)
            if match is None:
                raise PatchError(f"malformed notification-width patch hunk header: {line}")
            old_start = int(match.group(1))
            old_count = int(match.group(2) or "1")
            new_start = int(match.group(3))
            new_count = int(match.group(4) or "1")
            active = (old_start, old_count, new_start, new_count)
            old_seen = new_seen = 0
            hunk_count += 1
            continue
        if active is None:
            continue
        if line.startswith(" "):
            old_seen += 1
            new_seen += 1
        elif line.startswith("-"):
            old_seen += 1
        elif line.startswith("+"):
            new_seen += 1
        elif line.startswith("\\"):
            continue
        else:
            raise PatchError(f"malformed notification-width patch hunk body line: {line!r}")
    finish_hunk()
    if hunk_count == 0:
        raise PatchError("notification-width patch contains no unified-diff hunk")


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
            f"git {' '.join(arguments)} failed for {project}: "
            f"{output.strip() or error}"
        ) from error
    return result.stdout.strip()


def apply_patch_command(root: Path, patch_path: Path, *, dry_run: bool) -> None:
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
        raise PatchError(
            f"SystemUI compact notification-width patch {phase} failed: {output[-4000:]}"
        )


def write_report(path: Path, record: dict[str, object]) -> None:
    if path.is_symlink():
        raise PatchError(f"refusing a symlink as the notification-width report: {path}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", dir=path.parent, prefix=f".{path.name}.", delete=False
    ) as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


def apply_patch(
    aosp_root: Path, report_path: Path, supplied_patch_path: Path | None = None
) -> dict[str, object]:
    require_directory(aosp_root, "AOSP root")
    systemui_root = aosp_root / SYSTEMUI_PROJECT
    require_directory(systemui_root, "frameworks/base project")
    top_level = Path(run_git(systemui_root, "rev-parse", "--show-toplevel")).resolve()
    if top_level != systemui_root.resolve():
        raise PatchError(
            f"frameworks/base git root escaped the selected AOSP checkout: {top_level}"
        )
    revision = run_git(systemui_root, "rev-parse", "HEAD")
    if revision != SYSTEMUI_PROJECT_REVISION:
        raise PatchError(
            "frameworks/base revision drifted: "
            f"observed {revision}, expected {SYSTEMUI_PROJECT_REVISION} ({AOSP_TAG})"
        )

    patch_path = supplied_patch_path or (aosp_root / PATCH_RELATIVE)
    if supplied_patch_path is None and (
        not patch_path.is_file() or patch_path.is_symlink()
    ):
        patch_path = Path(__file__).resolve().parents[2] / PATCH_RELATIVE
    require_regular(patch_path, "SystemUI compact notification-width source patch")
    validate_unified_patch_hunks(patch_path)
    observed_patch = sha256_bytes(patch_path.read_bytes())
    if observed_patch != PATCH_SHA256:
        raise PatchError(
            "SystemUI compact notification-width source patch hash changed: "
            f"{observed_patch}, expected {PATCH_SHA256}"
        )

    source_path = systemui_root / SOURCE_FILE
    require_regular(source_path, f"SystemUI source {SOURCE_FILE}")
    observed_blob = run_git(systemui_root, "rev-parse", f"HEAD:{SOURCE_FILE}")
    if observed_blob != SOURCE_BLOB_SHA1:
        raise PatchError(
            f"SystemUI baseline blob drifted for {SOURCE_FILE}: "
            f"{observed_blob}, expected {SOURCE_BLOB_SHA1}"
        )
    before = sha256_bytes(source_path.read_bytes())
    if before == SOURCE_BEFORE_SHA256:
        apply_patch_command(aosp_root, patch_path, dry_run=True)
        apply_patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
    elif before == SOURCE_AFTER_SHA256:
        status = "already_applied"
    else:
        raise PatchError(
            "SystemUI NotificationStackScrollLayout has an unknown working-tree state: "
            + json.dumps(
                {
                    "observed": before,
                    "expected_before": SOURCE_BEFORE_SHA256,
                    "expected_after": SOURCE_AFTER_SHA256,
                },
                sort_keys=True,
            )
        )
    after = sha256_bytes(source_path.read_bytes())
    if after != SOURCE_AFTER_SHA256:
        raise PatchError(
            "SystemUI NotificationStackScrollLayout hash after patch is "
            f"{after}, expected {SOURCE_AFTER_SHA256}"
        )

    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": revision,
        "source_file": {
            "path": str(SYSTEMUI_PROJECT / SOURCE_FILE),
            "blob_sha1": SOURCE_BLOB_SHA1,
            "before_sha256": SOURCE_BEFORE_SHA256,
            "after_sha256": SOURCE_AFTER_SHA256,
        },
        "patch": {"path": str(PATCH_RELATIVE), "sha256": PATCH_SHA256},
        "contract": {
            "consumer": "NotificationStackScrollLayout.updateSidePadding",
            "resource": "config_skinnyNotifsInLandscape",
            "compact_landscape_value": False,
            "regular_landscape_value": True,
            "wide_landscape_value": False,
            "false_behavior": "mMinimumPaddings",
            "split_shade_enabled": False,
            "font_scale_clamped": False,
            "interaction_target_floor_dp": 48,
            "renderer_changed": False,
        },
        "source_inventory_roles": {
            "patch": "systemui-compact-notification-width-patch",
            "helper": "systemui-compact-notification-width-patch-script",
            "checkout_report": "systemui-compact-notification-width-patch-report",
            "exported_report": "systemui-compact-notification-width-patch-report-export",
        },
        "runtime_verified": False,
    }
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Apply the pinned Android 16 r4 compact notification-width patch."
    )
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--patch", type=Path)
    args = parser.parse_args()
    try:
        record = apply_patch(
            args.aosp_root.resolve(),
            args.report,
            args.patch.resolve() if args.patch is not None else None,
        )
    except PatchError as error:
        raise SystemExit(f"systemui-compact-notification-width: error: {error}") from error
    print(f"status={record['status']}")
    print(f"source_revision={record['source_project_revision']}")
    print(f"patch_sha256={PATCH_SHA256}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
