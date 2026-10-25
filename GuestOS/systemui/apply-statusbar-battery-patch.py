#!/usr/bin/env python3
"""Apply the Android 16 r4 compact-guest status-bar battery height patch.

Android 16's modern Compose battery path returns ``13.sp`` for the phone
status bar.  That makes the battery grow with ``fontScale`` even when the
product's fixed chrome resources resolve to dp.  This source-only helper
changes both the connected-display and regular paths to read the reviewed
unified battery height resource and use Android's
``TypedValue.deriveDimension`` inverse, which follows the platform's
non-linear font-scale converter instead of dividing by a raw fontScale value.

The helper accepts only the pinned AOSP revision and exact source before/after
hashes.  It is idempotent and writes a source-application receipt; it does not
claim that an image was built or that a booted status bar passed visual QA.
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
SYSTEMUI_PROJECT = Path("frameworks/base")
SYSTEMUI_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp.patch"
)
PATCH_SHA256 = "e87fb891d03680b33260ec62780da986beeb5ce7ba65910d47842765ff3676f5"
LEGACY_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp-legacy.patch"
)
LEGACY_PATCH_SHA256 = "81326cb66418b71d0c20815577c2562c86a1bcca2b72b9e4b279c91a94c8f6e5"
REPORT_SCHEMA = "meomeoplayer.android16-systemui-statusbar-battery-patch.v1"
SOURCE_FILE = Path(
    "packages/SystemUI/src/com/android/systemui/statusbar/pipeline/battery/ui/"
    "viewmodel/BatteryViewModel.kt"
)
SOURCE_BLOB_SHA1 = "06040fa8971613f0f4a4e037bc7b5731db99304b"
SOURCE_BEFORE_SHA256 = "9e31c70b48f82b4067bac16addfad6dd615741e13fa283ab8349bc841c93d749"
SOURCE_AFTER_SHA256 = "850ce788ea66e9fe2f061a6ef8dec8a5a887a18a4f4d19f54e2faa3d43b726e7"
LEGACY_SOURCE_AFTER_SHA256 = "86dba64bed1769504268b3cdd4383d312309d83cdf8126aaf17db2fa279d7e13"
LEGACY_RECEIPT_FILENAME = ".meomeoplayer-systemui-statusbar-battery-patch.json"
LEGACY_RECEIPT_ARCHIVE_FILENAME = ".meomeoplayer-systemui-statusbar-battery-patch.legacy.json"


class PatchError(RuntimeError):
    """Raised when the pinned status-bar battery source contract fails."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def require_regular(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{description} is missing or symlinked: {path}")


def require_directory(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_dir():
        raise PatchError(f"{description} is missing or symlinked: {path}")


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


def apply_patch_command(
    root: Path, patch_path: Path, *, dry_run: bool, reverse: bool = False
) -> None:
    command = [
        "patch",
        "--batch",
        "--fuzz=0",
        "--no-backup-if-mismatch",
        "-p1",
        "-d",
        str(root),
    ]
    if not reverse:
        command.insert(2, "--forward")
    else:
        command.insert(2, "-R")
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
        raise PatchError(f"status-bar battery patch {phase} failed: {output[-4000:]}")


def load_legacy_receipt(path: Path, expected_source_project: str) -> tuple[dict[str, object], str]:
    require_regular(path, "legacy status-bar battery receipt")
    receipt_sha256 = sha256_bytes(path.read_bytes())
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise PatchError(f"could not read legacy status-bar battery receipt: {error}") from error
    if not isinstance(value, dict):
        raise PatchError("legacy status-bar battery receipt is not a JSON object")
    if value.get("schema") != REPORT_SCHEMA:
        raise PatchError("legacy status-bar battery receipt has an unexpected schema")
    if value.get("status") not in {"applied", "already_applied"}:
        raise PatchError("legacy status-bar battery receipt does not record a verified application")
    if value.get("source_project") != expected_source_project:
        raise PatchError("legacy status-bar battery receipt has the wrong source project")
    if value.get("source_project_revision") != SYSTEMUI_PROJECT_REVISION:
        raise PatchError("legacy status-bar battery receipt has the wrong source revision")

    source_file = value.get("source_file")
    if not isinstance(source_file, dict):
        raise PatchError("legacy status-bar battery receipt has no source-file contract")
    expected_source_path = str(SYSTEMUI_PROJECT / SOURCE_FILE)
    expected_source = {
        "path": expected_source_path,
        "blob_sha1": SOURCE_BLOB_SHA1,
        "before_sha256": SOURCE_BEFORE_SHA256,
        "after_sha256": LEGACY_SOURCE_AFTER_SHA256,
    }
    if source_file != expected_source:
        raise PatchError("legacy status-bar battery receipt source contract does not match the known 022 state")

    patch = value.get("patch")
    if not isinstance(patch, dict) or patch != {
        "path": str(PATCH_RELATIVE),
        "sha256": LEGACY_PATCH_SHA256,
    }:
        raise PatchError("legacy status-bar battery receipt patch contract does not match the known 022 patch")

    contract = value.get("contract")
    if not isinstance(contract, dict):
        raise PatchError("legacy status-bar battery receipt has no consumer contract")
    expected_contract = {
        "consumer": "BatteryViewModel.getStatusBarBatteryHeight",
        "resource": "status_bar_battery_unified_icon_height",
        "phone_path": "fixed_dp_slot_independent_of_fontScale",
        "connected_displays_path": "status_bar_icon_scale_factor_sp",
        "renderer_changed": False,
    }
    if contract != expected_contract:
        raise PatchError("legacy status-bar battery receipt consumer contract is not the known 022 contract")
    if value.get("runtime_verified") is not False:
        raise PatchError("legacy status-bar battery receipt has an unexpected runtime verification state")
    return value, receipt_sha256


def archive_legacy_receipt(path: Path) -> Path:
    archive = path.with_name(LEGACY_RECEIPT_ARCHIVE_FILENAME)
    if archive.exists() or archive.is_symlink():
        raise PatchError(f"refusing to overwrite an existing legacy receipt archive: {archive}")
    os.replace(path, archive)
    return archive


def write_report(path: Path, record: dict[str, object]) -> None:
    if path.is_symlink():
        raise PatchError(f"refusing a symlink as the status-bar battery report: {path}")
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
    aosp_root: Path,
    report_path: Path,
    supplied_patch_path: Path | None = None,
    supplied_legacy_patch_path: Path | None = None,
) -> dict[str, object]:
    require_directory(aosp_root, "AOSP root")
    systemui_root = aosp_root / SYSTEMUI_PROJECT
    require_directory(systemui_root, "frameworks/base project")
    top_level = Path(run_git(systemui_root, "rev-parse", "--show-toplevel")).resolve()
    if top_level != systemui_root.resolve():
        raise PatchError(f"frameworks/base git root escaped the selected AOSP checkout: {top_level}")
    revision = run_git(systemui_root, "rev-parse", "HEAD")
    if revision != SYSTEMUI_PROJECT_REVISION:
        raise PatchError(
            "frameworks/base revision drifted: "
            f"observed {revision}, expected {SYSTEMUI_PROJECT_REVISION} ({AOSP_TAG})"
        )

    patch_path = supplied_patch_path or (aosp_root / PATCH_RELATIVE)
    if supplied_patch_path is None and (not patch_path.is_file() or patch_path.is_symlink()):
        patch_path = Path(__file__).resolve().parents[2] / PATCH_RELATIVE
    require_regular(patch_path, "status-bar battery source patch")
    observed_patch = sha256_bytes(patch_path.read_bytes())
    if observed_patch != PATCH_SHA256:
        raise PatchError(
            f"status-bar battery source patch hash changed: {observed_patch}, expected {PATCH_SHA256}"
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
    migration: dict[str, object] | None = None
    if before == SOURCE_BEFORE_SHA256:
        apply_patch_command(aosp_root, patch_path, dry_run=True)
        apply_patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
    elif before == SOURCE_AFTER_SHA256:
        status = "already_applied"
    elif before == LEGACY_SOURCE_AFTER_SHA256:
        legacy_receipt_path = aosp_root / LEGACY_RECEIPT_FILENAME
        _, legacy_receipt_sha256 = load_legacy_receipt(
            legacy_receipt_path, str(SYSTEMUI_PROJECT)
        )
        legacy_patch_path = supplied_legacy_patch_path
        if legacy_patch_path is None:
            legacy_patch_path = Path(__file__).resolve().parents[2] / LEGACY_PATCH_RELATIVE
        require_regular(legacy_patch_path, "known legacy status-bar battery source patch")
        observed_legacy_patch = sha256_bytes(legacy_patch_path.read_bytes())
        if observed_legacy_patch != LEGACY_PATCH_SHA256:
            raise PatchError(
                "known legacy status-bar battery source patch hash changed: "
                f"{observed_legacy_patch}, expected {LEGACY_PATCH_SHA256}"
            )
        archived_receipt_path = archive_legacy_receipt(legacy_receipt_path)
        apply_patch_command(aosp_root, legacy_patch_path, dry_run=True, reverse=True)
        apply_patch_command(aosp_root, legacy_patch_path, dry_run=False, reverse=True)
        reverted = sha256_bytes(source_path.read_bytes())
        if reverted != SOURCE_BEFORE_SHA256:
            raise PatchError(
                "legacy status-bar battery migration did not restore the pinned baseline: "
                f"{reverted}, expected {SOURCE_BEFORE_SHA256}"
            )
        apply_patch_command(aosp_root, patch_path, dry_run=True)
        apply_patch_command(aosp_root, patch_path, dry_run=False)
        status = "migrated_from_legacy"
        migration = {
            "from": "meomeoplayer-systemui-statusbar-battery-patch.v1-022",
            "legacy_receipt_path": str(legacy_receipt_path),
            "legacy_receipt_archive_path": str(archived_receipt_path),
            "legacy_receipt_sha256": legacy_receipt_sha256,
            "legacy_patch_path": str(LEGACY_PATCH_RELATIVE),
            "legacy_patch_sha256": LEGACY_PATCH_SHA256,
            "legacy_source_after_sha256": LEGACY_SOURCE_AFTER_SHA256,
            "restored_baseline_sha256": SOURCE_BEFORE_SHA256,
            "transition": "reverse_legacy_patch_then_apply_current_patch",
            "patch_fuzz": 0,
        }
    else:
        raise PatchError(
            "SystemUI BatteryViewModel has an unknown working-tree state: "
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
            f"SystemUI BatteryViewModel hash after patch is {after}, expected {SOURCE_AFTER_SHA256}"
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
            "consumer": "BatteryViewModel.getStatusBarBatteryHeight",
            "resource": "status_bar_battery_unified_icon_height",
            "phone_path": "fixed_dp_slot_independent_of_fontScale",
            "connected_displays_path": "fixed_dp_slot_independent_of_fontScale",
            "renderer_changed": False,
        },
        "source_inventory_roles": {
            "patch": "systemui-statusbar-battery-patch",
            "helper": "systemui-statusbar-battery-patch-script",
            "checkout_report": "systemui-statusbar-battery-patch-report",
            "exported_report": "systemui-statusbar-battery-patch-report-export",
        },
        "runtime_verified": False,
    }
    if migration is not None:
        record["migration"] = migration
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Apply the pinned Android 16 r4 status-bar battery accessibility patch."
    )
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--patch", type=Path)
    parser.add_argument("--legacy-patch", type=Path)
    args = parser.parse_args()
    try:
        record = apply_patch(
            args.aosp_root.resolve(),
            args.report,
            args.patch.resolve() if args.patch is not None else None,
            args.legacy_patch.resolve() if args.legacy_patch is not None else None,
        )
    except PatchError as error:
        raise SystemExit(f"systemui-statusbar-battery: error: {error}") from error
    print(f"status={record['status']}")
    print(f"source_revision={record['source_project_revision']}")
    print(f"patch_sha256={PATCH_SHA256}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
