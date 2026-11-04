#!/usr/bin/env python3
"""Apply the pinned Android 16 r4 compact notification scroll policy.

The compact 400x225dp landscape guest can have less initial viewport height
than one font-scale-aware notification row plus the shelf.  Stock
StackScrollAlgorithm then classifies every row as shelf overflow before the
user can scroll it.  This source patch adds a narrowly qualified policy:
when the compact resource is enabled, the shade is steadily expanded, and
that first-row budget does not fit, the shelf is hidden and notification rows
remain in the normal scroll content. Collapsed shade, keyguard, dozing/AOD,
and expansion-transition states retain stock shelf handling.

This helper accepts one exact AOSP source revision and exact before/after
hashes for both the Java algorithm and the SystemUI resource declaration.  It
is idempotent only at the recorded after-state and writes a source-application
receipt.  It does not claim that an image was built, booted, rendered, or
accessibility-tested.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile


AOSP_TAG = "android-16.0.0_r4"
SYSTEMUI_PROJECT = Path("frameworks/base")
SYSTEMUI_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-scroll.patch"
)
PATCH_SHA256 = "f3a095eb94bbc4e38443b12fe928af8bf0bd7e04ff9f08c67c8f42fabfbdaab8"
REPORT_SCHEMA = "meomeoplayer.android16-systemui-compact-notification-scroll-patch.v1"
SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
        "StackScrollAlgorithm.java"
    ): {
        "blob_sha1": "918db535ce7bffe254241b59c2048ac199655c61",
        "before_sha256": "92732b7972e270bad1f829723c560b466ea3edbc62ea91161dd3d98ea13dec36",
        "after_sha256": "f9b9f3dfecd59cddf794bf98fdb22f3b86ee87a837d71f82f9d85eb6b0091839",
    },
    Path("packages/SystemUI/res/values/config.xml"): {
        "blob_sha1": "4a633064e6d8fedd492c414925e70b71f98b6870",
        "before_sha256": "754eb97f0910330fdbe655418bee97dc1d80efc1dc045a9a996bf3999e7a5098",
        "after_sha256": "ca20798bbcf0c31436d146416b45844646732a2aedb0204bdfdee2323b9313ef",
    },
}
SOURCE_BEFORE_SHA256 = {
    path: values["before_sha256"] for path, values in SOURCE_FILES.items()
}
SOURCE_AFTER_SHA256 = {
    path: values["after_sha256"] for path, values in SOURCE_FILES.items()
}


class PatchError(RuntimeError):
    """Raised when the pinned notification-scroll source contract fails."""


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
        raise PatchError(f"could not read notification-scroll patch for hunk validation: {error}") from error

    active: tuple[int, int, int, int] | None = None
    old_seen = new_seen = 0
    hunk_count = 0

    def finish_hunk() -> None:
        nonlocal active
        if active is None:
            return
        old_expected, new_expected = active[1], active[3]
        if (old_seen, new_seen) != (old_expected, new_expected):
            raise PatchError(
                "notification-scroll patch hunk line count mismatch: "
                f"header expects old={old_expected}, new={new_expected}; "
                f"body has old={old_seen}, new={new_seen}"
            )

    for line in lines:
        if line.startswith("diff --git"):
            finish_hunk()
            active = None
            continue
        if line.startswith("@@"):
            finish_hunk()
            match = _HUNK_HEADER.fullmatch(line)
            if match is None:
                raise PatchError(f"malformed notification-scroll patch hunk header: {line}")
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
            raise PatchError(f"malformed notification-scroll patch hunk body line: {line!r}")
    finish_hunk()
    if hunk_count == 0:
        raise PatchError("notification-scroll patch contains no unified-diff hunk")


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
            f"SystemUI compact notification-scroll patch {phase} failed: {output[-4000:]}"
        )


def write_report(path: Path, record: dict[str, object]) -> None:
    if path.is_symlink():
        raise PatchError(f"refusing a symlink as the notification-scroll report: {path}")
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
            f"{revision}, expected {SYSTEMUI_PROJECT_REVISION} ({AOSP_TAG})"
        )

    patch_path = supplied_patch_path or (aosp_root / PATCH_RELATIVE)
    if supplied_patch_path is None and (
        not patch_path.is_file() or patch_path.is_symlink()
    ):
        patch_path = Path(__file__).resolve().parents[2] / PATCH_RELATIVE
    require_regular(patch_path, "SystemUI compact notification-scroll source patch")
    validate_unified_patch_hunks(patch_path)
    observed_patch = sha256_bytes(patch_path.read_bytes())
    if observed_patch != PATCH_SHA256:
        raise PatchError(
            "SystemUI compact notification-scroll source patch hash changed: "
            f"{observed_patch}, expected {PATCH_SHA256}"
        )

    source_paths = {
        source_path: systemui_root / source_path for source_path in SOURCE_FILES
    }
    for source_path, absolute_path in source_paths.items():
        require_regular(absolute_path, f"SystemUI source {source_path}")
        observed_blob = run_git(systemui_root, "rev-parse", f"HEAD:{source_path}")
        expected_blob = SOURCE_FILES[source_path]["blob_sha1"]
        if observed_blob != expected_blob:
            raise PatchError(
                f"SystemUI baseline blob drifted for {source_path}: "
                f"{observed_blob}, expected {expected_blob}"
            )

    observed_before = {
        source_path: sha256_bytes(absolute_path.read_bytes())
        for source_path, absolute_path in source_paths.items()
    }
    if observed_before == SOURCE_BEFORE_SHA256:
        apply_patch_command(aosp_root, patch_path, dry_run=True)
        apply_patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
    elif observed_before == SOURCE_AFTER_SHA256:
        status = "already_applied"
    else:
        raise PatchError(
            "SystemUI compact notification-scroll source has an unknown working-tree state: "
            + json.dumps(
                {
                    str(path): {
                        "observed": observed_before[path],
                        "expected_before": SOURCE_BEFORE_SHA256[path],
                        "expected_after": SOURCE_AFTER_SHA256[path],
                    }
                    for path in SOURCE_FILES
                },
                sort_keys=True,
            )
        )

    observed_after = {
        source_path: sha256_bytes(absolute_path.read_bytes())
        for source_path, absolute_path in source_paths.items()
    }
    if observed_after != SOURCE_AFTER_SHA256:
        raise PatchError(
            "SystemUI compact notification-scroll source hashes after patch do not "
            "match the reviewed after-state: "
            + json.dumps({str(path): observed_after[path] for path in SOURCE_FILES}, sort_keys=True)
        )

    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": revision,
        "source_files": [
            {
                "path": str(SYSTEMUI_PROJECT / source_path),
                "blob_sha1": SOURCE_FILES[source_path]["blob_sha1"],
                "before_sha256": SOURCE_BEFORE_SHA256[source_path],
                "after_sha256": SOURCE_AFTER_SHA256[source_path],
            }
            for source_path in SOURCE_FILES
        ],
        "patch": {"path": str(PATCH_RELATIVE), "sha256": PATCH_SHA256},
        "contract": {
            "consumer": "StackScrollAlgorithm.initAlgorithmState/updateChild",
            "resource": "config_compact_notification_scroll",
            "compact_policy": "keep_notification_rows_scrollable_when_row_plus_shelf_does_not_fit",
            "shelf_behavior_when_budget_is_insufficient": "hidden_while_rows_remain_scrollable",
            "activation_state": "expanded_shade_only",
            "guarded_states": [
                "collapsed_shade",
                "keyguard",
                "dozing",
                "expansion_changing",
            ],
            "row_minimum_height_unchanged": True,
            "height_budget_scope": "first_notification_row_plus_shelf_and_inter_element_padding; leading_media_or_header_offsets_remain_stock",
            "interaction_target_floor_dp": 48,
            "font_scale_clamped": False,
            "regular_and_tall_layouts_unchanged": True,
            "renderer_changed": False,
        },
        "source_inventory_roles": {
            "patch": "systemui-compact-notification-scroll-patch",
            "helper": "systemui-compact-notification-scroll-patch-script",
            "checkout_report": "systemui-compact-notification-scroll-patch-report",
            "exported_report": "systemui-compact-notification-scroll-patch-report-export",
        },
        "runtime_verified": False,
    }
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Apply the pinned Android 16 r4 compact notification-scroll patch."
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
        raise SystemExit(f"systemui-compact-notification-scroll: error: {error}") from error
    print(f"status={record['status']}")
    print(f"source_revision={record['source_project_revision']}")
    print(f"patch_sha256={PATCH_SHA256}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
