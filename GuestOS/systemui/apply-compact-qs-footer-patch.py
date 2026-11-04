#!/usr/bin/env python3
"""Apply the bounded Android 16 r4 Quick Settings footer layout correction.

The r4 footer uses a weighted text child inside a Row that is measured at its
intrinsic width.  At the 400x225dp high-density profile, the active-service
footer can therefore paint state icons into the label.  This patch keeps the
AOSP ``AnimatedContent``, native action controls, semantics and text ellipsis,
but gives both text rows the finite width that the weighted label requires.

This helper is deliberately separate from the compact-height migration helper:
it runs after the pinned compact-QS and continuous-corners patches, verifies the
captured V15 postimage as its preimage, and changes exactly one AOSP source file.
It proves source application only; it does not claim a build, boot, rendered
screenshot, animation settling, or accessibility traversal.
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
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-footer-accessibility.patch"
)
PATCH_SHA256 = "91c5e8e750c3e61ec80954f1461771fd91e900e76b6653e2fffc614aa7b816be"
SOURCE_RELATIVE = Path(
    "packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/"
    "FooterActions.kt"
)
SOURCE_PATH = SYSTEMUI_PROJECT / SOURCE_RELATIVE
SOURCE_BEFORE_SHA256 = "eb1143e135a7e28572192249dc06ee7b0c7f03a49bfe6c544e2767a212ac68b7"
SOURCE_AFTER_SHA256 = "9791c80d2e745a630e3a3429d0beb332987d977a8608e400df92353a9dcbe2e5"
REPORT_SCHEMA = "meomeoplayer.android16-systemui-compact-qs-footer-patch.v1"


class PatchError(RuntimeError):
    """Raised when the pinned footer source contract cannot be applied."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def require_directory(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_dir():
        raise PatchError(f"{description} is missing or symlinked: {path}")


def require_regular(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_file():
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


def write_report(report_path: Path, record: dict[str, object]) -> None:
    if report_path.is_symlink():
        raise PatchError(f"refusing a symlink as the SystemUI footer patch report: {report_path}")
    report_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", dir=report_path.parent, prefix=f".{report_path.name}.", delete=False
    ) as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, report_path)


def resolve_patch(supplied: Path | None) -> Path:
    candidate = supplied or (Path(__file__).resolve().parents[2] / PATCH_RELATIVE)
    require_regular(candidate, "SystemUI compact QS footer source patch")
    observed = sha256_bytes(candidate.read_bytes())
    if observed != PATCH_SHA256:
        raise PatchError(
            "SystemUI compact QS footer source patch hash changed: "
            f"{observed}, expected {PATCH_SHA256}"
        )
    return candidate


def apply_patch(
    aosp_root: Path, report_path: Path, supplied_patch: Path | None = None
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

    patch_path = resolve_patch(supplied_patch)
    source = systemui_root / SOURCE_RELATIVE
    require_regular(source, f"SystemUI source {SOURCE_RELATIVE}")
    before = sha256_bytes(source.read_bytes())
    if before == SOURCE_BEFORE_SHA256:
        status = "applied"
        run_git(systemui_root, "apply", "--check", "-p3", str(patch_path))
        run_git(systemui_root, "apply", "-p3", str(patch_path))
    elif before == SOURCE_AFTER_SHA256:
        status = "already_applied"
    else:
        raise PatchError(
            "SystemUI footer source has an unknown working-tree state: "
            f"observed {before}, expected before {SOURCE_BEFORE_SHA256} or "
            f"after {SOURCE_AFTER_SHA256}"
        )

    after = sha256_bytes(source.read_bytes())
    if after != SOURCE_AFTER_SHA256:
        raise PatchError(
            "SystemUI footer source hash after patch does not match the reviewed result: "
            f"{after}, expected {SOURCE_AFTER_SHA256}"
        )

    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": revision,
        "application_order": [
            "compact-qs",
            "continuous-corners",
            "compact-qs-footer-accessibility",
        ],
        "source_files": [
            {
                "path": str(SOURCE_PATH),
                "before_sha256": SOURCE_BEFORE_SHA256,
                "after_sha256": SOURCE_AFTER_SHA256,
            }
        ],
        "patch": {"path": str(PATCH_RELATIVE), "sha256": PATCH_SHA256},
        "layout_contract": {
            "footer_action_button_dp": 48,
            "footer_actions_height_dp": 60,
            "footer_text_row_width": "finite_parent_width",
            "weighted_text_ellipsis": True,
            "native_animated_content_preserved": True,
            "font_scale_clamped": False,
            "density_overridden": False,
            "renderer_changed": False,
            "navigation_touched": False,
        },
        "runtime_verified": False,
    }
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Apply the pinned Android 16 r4 compact Quick Settings footer correction."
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
        raise SystemExit(f"systemui-compact-qs-footer: error: {error}") from error
    print(f"status={record['status']}")
    print(f"source_revision={record['source_project_revision']}")
    print(f"patch_sha256={PATCH_SHA256}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
