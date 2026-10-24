#!/usr/bin/env python3
"""Apply the pinned Android 16 r4 compact Quick Settings Compose patch.

The 400x225dp high-density landscape guest needs the AOSP bounded vertical
scroll owner to remain intact while the horizontal tile pager keeps a complete
minimum row.  This helper stages that small source patch in the pinned
``frameworks/base`` checkout, verifies the exact r4 project revision and both
reviewed source hashes, and writes a receipt that the guest build can export.

It is deliberately idempotent: an exact r4 source file pair is patched once;
the exact reviewed after-state is accepted on a resumed build.  Any other
working-tree state is rejected before ``patch`` runs.  This helper proves
source application only; it does not claim that an image was built, booted,
GPU-rendered, or accessibility-tested.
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
PATCH_RELATIVE = Path("GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch")
PATCH_SHA256 = "a5938a64057fec6eeb6ae0a83e17b368968888471c7201799dadfa11db34cfd5"
REPORT_SCHEMA = "meomeoplayer.android16-systemui-compact-qs-patch.v1"

SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): {
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "ccd7480d6f507de9fa88da8f8b84e53f64da5f1873bd41e3ec7e5561579fcae4",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): {
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "ee8470351db9fddaac26a8cbef21ba5b086989b0a8f853b7f9740e44114ece8d",
    },
}


class PatchError(RuntimeError):
    """Raised when the pinned SystemUI source contract cannot be applied."""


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
            f"git {' '.join(arguments)} failed for {project}: "
            f"{output.strip() or error}"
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
        raise PatchError(f"SystemUI compact QS patch {phase} failed: {output[-4000:]}")


def write_report(report_path: Path, record: dict[str, object]) -> None:
    if report_path.is_symlink():
        raise PatchError(f"refusing a symlink as the SystemUI patch report: {report_path}")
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
    if supplied_patch_path is None and (not patch_path.is_file() or patch_path.is_symlink()):
        patch_path = Path(__file__).resolve().parents[2] / PATCH_RELATIVE
    require_regular(patch_path, "SystemUI compact QS source patch")
    observed_patch_sha256 = sha256_bytes(patch_path.read_bytes())
    if observed_patch_sha256 != PATCH_SHA256:
        raise PatchError(
            "SystemUI compact QS source patch hash changed: "
            f"{observed_patch_sha256}, expected {PATCH_SHA256}"
        )

    source_paths: dict[Path, Path] = {}
    for relative in SOURCE_FILES:
        path = systemui_root / relative
        require_regular(path, f"SystemUI source {relative}")
        source_paths[relative] = path
        observed_blob = run_git(systemui_root, "rev-parse", f"HEAD:{relative}")
        expected_blob = SOURCE_FILES[relative]["blob_sha1"]
        if observed_blob != expected_blob:
            raise PatchError(
                f"SystemUI baseline blob drifted for {relative}: "
                f"{observed_blob}, expected {expected_blob}"
            )

    before_hashes = {
        relative: sha256_bytes(path.read_bytes())
        for relative, path in source_paths.items()
    }
    expected_before = {
        relative: values["before_sha256"] for relative, values in SOURCE_FILES.items()
    }
    expected_after = {
        relative: values["after_sha256"] for relative, values in SOURCE_FILES.items()
    }
    if before_hashes == expected_before:
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
    elif before_hashes == expected_after:
        status = "already_applied"
    else:
        details = {
            str(relative): {
                "observed": before_hashes[relative],
                "expected_before": expected_before[relative],
                "expected_after": expected_after[relative],
            }
            for relative in SOURCE_FILES
        }
        raise PatchError(
            "SystemUI source has an unknown working-tree state: "
            + json.dumps(details, sort_keys=True)
        )

    after_hashes = {
        relative: sha256_bytes(path.read_bytes())
        for relative, path in source_paths.items()
    }
    if after_hashes != expected_after:
        raise PatchError(
            "SystemUI source hashes after patch do not match the reviewed result: "
            + json.dumps(
                {str(relative): after_hashes[relative] for relative in SOURCE_FILES},
                sort_keys=True,
            )
        )

    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": revision,
        "source_files": [
            {
                "path": str(SYSTEMUI_PROJECT / relative),
                "blob_sha1": values["blob_sha1"],
                "before_sha256": values["before_sha256"],
                "after_sha256": values["after_sha256"],
            }
            for relative, values in SOURCE_FILES.items()
        ],
        "patch": {
            "path": str(PATCH_RELATIVE),
            "sha256": PATCH_SHA256,
        },
        "layout_contract": {
            "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
            "fixed_footer": True,
            "pager_minimum_tile_height_dp": 72,
            "pager_content_measurement": "intrinsic_in_outer_vertical_scroll",
            "pager_clips_to_viewport": True,
            "nested_vertical_scroll": False,
            "font_scale_clamped": False,
            "renderer_changed": False,
            "interaction_target_floor_dp": 48,
        },
        "source_inventory_roles": {
            "patch": "systemui-compact-qs-patch",
            "helper": "systemui-compact-qs-patch-script",
            "checkout_report": "systemui-compact-qs-patch-report",
            "exported_report": "systemui-compact-qs-patch-report-export",
        },
        "runtime_verified": False,
    }
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Apply the pinned Android 16 r4 compact Quick Settings Compose patch."
    )
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument(
        "--patch",
        type=Path,
        help="source patch path when the product checkout is not adjacent to this helper",
    )
    args = parser.parse_args()
    try:
        record = apply_patch(
            args.aosp_root.resolve(),
            args.report,
            args.patch.resolve() if args.patch is not None else None,
        )
    except PatchError as error:
        raise SystemExit(f"systemui-compact-qs: error: {error}") from error
    print(f"status={record['status']}")
    print(f"source_revision={record['source_project_revision']}")
    print(f"patch_sha256={PATCH_SHA256}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
