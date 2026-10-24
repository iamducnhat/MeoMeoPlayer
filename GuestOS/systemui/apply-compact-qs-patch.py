#!/usr/bin/env python3
"""Apply the pinned Android 16 r4 compact Quick Settings Compose patch.

The 400x225dp high-density landscape guest needs the AOSP bounded vertical
scroll owner to remain intact while the horizontal tile pager keeps a complete
minimum row.  This helper stages that small source patch in the pinned
``frameworks/base`` checkout, verifies the exact r4 project revision and both
reviewed source hashes, and writes a receipt that the guest build can export.

It is deliberately idempotent: an exact r4 source file pair is patched once;
the exact reviewed after-state is accepted on a resumed build.  A checkout
left at the exact predecessor patch can be migrated only when its old receipt
and old patch bytes also match; the helper archives that receipt, reverses the
predecessor with a checked ``git apply``, and applies the current patch.  Any
other working-tree state is rejected before mutation.  This helper proves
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
LEGACY_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-legacy.patch"
)
# The first migration receipt was produced before the predecessor patch was
# renamed.  Keep accepting that exact historical path only when its reviewed
# predecessor bytes, source revision, and source post-images all match below.
# This is a compatibility binding for an existing receipt, not a wildcard
# path allowance.
HISTORICAL_LEGACY_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch"
)
LEGACY_PATCH_SHA256 = "eedb10af4e8df369a8aeaea7eda8cb2fb75007d1754f83911ac8d6c14556e43a"
LEGACY_REPORT_SUFFIX = ".legacy-v1.json"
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

# The remote incremental builder may still contain the exact source state
# produced by the first compact-QS patch.  That patch was product-owned, but
# its measurement topology was later replaced.  Keep this transition
# contract separate from the current source contract so a stale or unrelated
# working tree can never be "fixed" by a broad reset.
LEGACY_SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): {
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "6b164a450a030cd10da10e05f49be44c6df0d5d3c011ad1213cb7f578d3de5bc",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): {
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "732199b730adf8b531af8bde3a130fc8e524ebe4d51270c8af06615d53490393",
    },
}

LEGACY_LAYOUT_CONTRACT = {
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
    "fixed_footer": True,
    "pager_minimum_tile_height_dp": 72,
    "pager_content_measurement": "unbounded_vertical_wrap_content",
    "pager_clips_to_viewport": True,
    "nested_vertical_scroll": False,
    "font_scale_clamped": False,
    "renderer_changed": False,
    "interaction_target_floor_dp": 48,
}

SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-compact-qs-patch",
    "helper": "systemui-compact-qs-patch-script",
    "checkout_report": "systemui-compact-qs-patch-report",
    "exported_report": "systemui-compact-qs-patch-report-export",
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


def legacy_report_path(report_path: Path) -> Path:
    """Return the sidecar used to retain the exact pre-migration receipt."""

    return report_path.with_name(f"{report_path.stem}{LEGACY_REPORT_SUFFIX}")


def read_json_object(path: Path, description: str) -> tuple[dict[str, object], bytes]:
    require_regular(path, description)
    raw = path.read_bytes()
    try:
        value = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise PatchError(f"{description} is not valid UTF-8 JSON: {path}") from error
    if not isinstance(value, dict):
        raise PatchError(f"{description} must contain a JSON object: {path}")
    return value, raw


def source_file_records(source_contract: dict[Path, dict[str, str]]) -> list[dict[str, str]]:
    return [
        {
            "path": str(SYSTEMUI_PROJECT / relative),
            "blob_sha1": values["blob_sha1"],
            "before_sha256": values["before_sha256"],
            "after_sha256": values["after_sha256"],
        }
        for relative, values in source_contract.items()
    ]


def validate_legacy_receipt(report_path: Path) -> tuple[dict[str, object], bytes]:
    """Validate the exact old receipt before any source mutation."""

    value, raw = read_json_object(report_path, "legacy SystemUI compact QS receipt")
    expected_patch_paths = {
        str(LEGACY_PATCH_RELATIVE),
        str(HISTORICAL_LEGACY_PATCH_RELATIVE),
    }
    checks = [("schema", value.get("schema"), REPORT_SCHEMA)]
    for field, observed, expected in checks:
        if observed != expected:
            raise PatchError(
                f"legacy SystemUI compact QS receipt {field} mismatch: "
                f"observed {observed!r}, expected {expected!r}"
            )
    if value.get("status") != "already_applied":
        raise PatchError(
            "legacy SystemUI compact QS receipt must be the recorded "
            f"already_applied state, got {value.get('status')!r}"
        )
    expected_scalars = {
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": SYSTEMUI_PROJECT_REVISION,
        "runtime_verified": False,
    }
    for field, expected in expected_scalars.items():
        if value.get(field) != expected:
            raise PatchError(
                f"legacy SystemUI compact QS receipt {field} mismatch: "
                f"observed {value.get(field)!r}, expected {expected!r}"
            )
    patch = value.get("patch")
    patch_path = patch.get("path") if isinstance(patch, dict) else None
    if (
        not isinstance(patch, dict)
        or not isinstance(patch_path, str)
        or patch_path not in expected_patch_paths
        or patch.get("sha256") != LEGACY_PATCH_SHA256
    ):
        raise PatchError(
            "legacy SystemUI compact QS receipt patch record does not match "
            f"the pinned predecessor: observed {patch!r}, expected one of "
            f"{sorted(expected_patch_paths)!r} with sha256 {LEGACY_PATCH_SHA256}"
        )
    if value.get("source_files") != source_file_records(LEGACY_SOURCE_FILES):
        raise PatchError(
            "legacy SystemUI compact QS receipt source_files do not match the "
            "pinned predecessor source contract"
        )
    if value.get("layout_contract") != LEGACY_LAYOUT_CONTRACT:
        raise PatchError(
            "legacy SystemUI compact QS receipt layout_contract does not match "
            "the recorded predecessor contract"
        )
    if value.get("source_inventory_roles") != SOURCE_INVENTORY_ROLES:
        raise PatchError(
            "legacy SystemUI compact QS receipt source_inventory_roles do not "
            "match the recorded producer contract"
        )
    return value, raw


def archive_legacy_receipt(report_path: Path, raw: bytes) -> Path:
    """Archive the old receipt byte-for-byte, refusing conflicting sidecars."""

    archived = legacy_report_path(report_path)
    if archived.is_symlink():
        raise PatchError(f"refusing a symlink as the legacy receipt archive: {archived}")
    if archived.exists():
        require_regular(archived, "legacy receipt archive")
        if archived.read_bytes() != raw:
            raise PatchError(
                f"legacy receipt archive already exists with different bytes: {archived}"
            )
        return archived
    archived.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "wb",
        dir=archived.parent,
        prefix=f".{archived.name}.",
        delete=False,
    ) as stream:
        stream.write(raw)
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, archived)
    return archived


def resolve_legacy_patch(current_patch_path: Path) -> Path:
    """Find the tracked predecessor patch without accepting a symlink."""

    adjacent = current_patch_path.parent / LEGACY_PATCH_RELATIVE.name
    if adjacent.is_file() and not adjacent.is_symlink():
        candidate = adjacent
    else:
        candidate = Path(__file__).resolve().parents[2] / LEGACY_PATCH_RELATIVE
    require_regular(candidate, "legacy SystemUI compact QS source patch")
    observed = sha256_bytes(candidate.read_bytes())
    if observed != LEGACY_PATCH_SHA256:
        raise PatchError(
            "legacy SystemUI compact QS source patch hash changed: "
            f"{observed}, expected {LEGACY_PATCH_SHA256}"
        )
    return candidate


def reverse_legacy_patch(systemui_root: Path, legacy_patch_path: Path) -> None:
    """Reverse only the verified predecessor patch at the frameworks/base root."""

    # The patch paths include ``a/frameworks/base``.  From the frameworks/base
    # repository root, -p3 leaves the source-relative ``packages/...`` path.
    run_git(
        systemui_root,
        "apply",
        "--reverse",
        "--check",
        "-p3",
        str(legacy_patch_path),
    )
    run_git(
        systemui_root,
        "apply",
        "--reverse",
        "-p3",
        str(legacy_patch_path),
    )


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
    legacy_after = {
        relative: values["after_sha256"]
        for relative, values in LEGACY_SOURCE_FILES.items()
    }
    migration: dict[str, object] | None = None
    if before_hashes == expected_before:
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
    elif before_hashes == legacy_after:
        # A previous build may have left the exact first-generation patch in
        # the shared checkout.  Validate its receipt and patch bytes before
        # touching either source file; then use git's reverse check at the
        # frameworks/base boundary.  No reset, checkout, or broad cleanup is
        # permitted here because the rest of AOSP may contain unrelated work.
        _, legacy_raw = validate_legacy_receipt(report_path)
        legacy_patch_path = resolve_legacy_patch(patch_path)
        archived_receipt = archive_legacy_receipt(report_path, legacy_raw)
        reverse_legacy_patch(systemui_root, legacy_patch_path)
        before_hashes = {
            relative: sha256_bytes(path.read_bytes())
            for relative, path in source_paths.items()
        }
        if before_hashes != expected_before:
            raise PatchError(
                "reversing the verified legacy SystemUI compact QS patch did not "
                "restore the reviewed current-patch baseline: "
                + json.dumps(
                    {str(relative): before_hashes[relative] for relative in SOURCE_FILES},
                    sort_keys=True,
                )
            )
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
        migration = {
            "from": "legacy-v1",
            "legacy_patch": {
                "path": str(LEGACY_PATCH_RELATIVE),
                "sha256": LEGACY_PATCH_SHA256,
            },
            "legacy_receipt": {
                "archive_path": str(archived_receipt.name),
                "sha256": sha256_bytes(legacy_raw),
            },
            "reverse": "git-apply-reverse-check-p3",
        }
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
        "source_inventory_roles": SOURCE_INVENTORY_ROLES,
        "runtime_verified": False,
    }
    if migration is not None:
        record["migration"] = migration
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
