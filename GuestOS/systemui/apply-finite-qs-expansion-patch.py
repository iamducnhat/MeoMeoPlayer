#!/usr/bin/env python3
"""Apply the reviewed Android 16 r4 finite Quick Settings expansion successor.

Android 16 r4 computes the Quick Settings fraction by dividing by the
expansion range.  On the compact 320/640-density phone profile the minimum
and maximum heights can be equal, so that division produces ``NaN`` and the
Compose QS tree receives non-finite alpha values.  The successor keeps the
accepted finite fraction guard, recomputes the expansion state even when the
requested height equals the cached height, and promotes a zero-range QS only
for a fully expanded outer shade or explicit immediate expansion.  The
positive-range, hidden-animation, overscroll, doze, and animation-away guards
remain intact.

The helper is fail-closed and idempotent.  It accepts only the pinned
frameworks/base revision, the exact baseline blob and source SHA-256, the
accepted V25 after-state through a strict migration patch, or the exact
reviewed successor after-state.  It applies checked unified patches with zero
fuzz and emits a source-application receipt.  It does not claim an AOSP build,
booted SystemUI process, rendered Quick Settings surface, or runtime QA result.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


AOSP_TAG = "android-16.0.0_r4"
SYSTEMUI_PROJECT = Path("frameworks/base")
SYSTEMUI_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-finite-qs-expansion.patch"
)
PATCH_SHA256 = "e64ed77020bde5f47e9c8b5d28588209db5de1b599d6c5c2dea85e672cd34fb5"
LEGACY_PATCH_SHA256 = "67d798e7646f91a1eeb25b68d1ada1b3ef09cec6d71981a6736d78ad18fa7fa6"
LEGACY_HELPER_SHA256 = "0f96a142d3be24f6b6287360667c963f39bf5fa8d7a2f6812e273b1fa6fed317"
LEGACY_PROVENANCE_SHA256 = "826d352df3bc283c159433013fb8a28888da32e49478f41373cac06d4e20e308"
LEGACY_PATCH_ARCHIVE_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-finite-qs-expansion-v25-legacy.patch"
)
LEGACY_PROVENANCE_ARCHIVE_RELATIVE = Path(
    "GuestOS/systemui/provenance/android-16.0.0_r4-finite-qs-expansion-v25-legacy.json"
)
REPORT_SCHEMA = "meomeoplayer.android16-systemui-finite-qs-expansion-patch.v2"
LEGACY_REPORT_SCHEMA = "meomeoplayer.android16-systemui-finite-qs-expansion-patch.v1"

SOURCE_FILE = Path(
    "packages/SystemUI/src/com/android/systemui/shade/QuickSettingsControllerImpl.java"
)
SOURCE_BLOB_SHA1 = "9391d2785473e75e3ecade6605043cda83bfe227"
SOURCE_BEFORE_SHA256 = "05f36a630af185097361dcf1b61d59f1be7c024ee8800dac62ef36f71fb043ee"
SOURCE_AFTER_SHA256 = "056d7e7d7a5c8f066875efad4b8949b4af1c8a4161ba5bb208fffec40a64cb6b"
LEGACY_SOURCE_AFTER_SHA256 = "2d2393c8e57ba4ce43d38ed64bd644c552e1320049c6ae25f3b9e8afa58284ce"
MIGRATION_PATCH_SHA256 = "8c4142f04e31f988ac480b3f93249af3ee1ce3ce83ca9208727950d9fee849ff"
V26_LEGACY_PATCH_SHA256 = "b21f172aeaff9266c2f2a79bed619b14578efaa8461057deb6252aef7f51ff40"
V26_LEGACY_HELPER_SHA256 = "09e453e1378fa8271978362a5733fcbbb671cd8830fe5198019fb925ab414d76"
V26_LEGACY_PROVENANCE_SHA256 = "f43b0d0f10fc9f0fd242619c6bbfd33a4c0faea83d66105ddd6899c1cc48044c"
V26_LEGACY_SOURCE_AFTER_SHA256 = "d83c0d2e9df60c4d1a1dde496a19006cce6b2aea60f5ac9acdc4241bffa1da39"
V26_LEGACY_PATCH_ARCHIVE_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-finite-qs-expansion-v26-legacy.patch"
)
V26_LEGACY_HELPER_ARCHIVE_RELATIVE = Path(
    "GuestOS/systemui/apply-finite-qs-expansion-v26-legacy.py"
)
V26_LEGACY_PROVENANCE_ARCHIVE_RELATIVE = Path(
    "GuestOS/systemui/provenance/android-16.0.0_r4-finite-qs-expansion-v26-legacy.json"
)
V26_MIGRATION_PATCH_SHA256 = "f22b496179a8e617bb0ac0bf822f7e1e21db99f84f4c6d72819e4d09ccf282ff"

EXPANSION_CONTRACT = {
    "consumer": "QuickSettingsControllerImpl.computeExpansionFraction and setExpansionHeight",
    "zero_length_range_guard": "mMaxExpansionHeight - mMinExpansionHeight <= 0",
    "collapsed_outer_shade_result": "0 when mShadeExpandedFraction <= 0 or mShadeExpandedHeight <= 0",
    "expanded_outer_shade_result": "1 only when maxHeight > 0, mShadeExpandedFraction > 0, mShadeExpandedHeight > 0, (mShadeExpandedFraction >= 1 or isExpandImmediate), and not mAnimatingHiddenFromCollapsed",
    "zero_length_logical_qs_expansion": "promote only when maxHeight > 0 and shade is fully expanded (fraction >= 1) or isExpandImmediate, with positive shade height",
    "zero_length_logical_qs_collapse": "collapse when the outer shade is closed or the zero-range expansion intent is absent",
    "equal_height_state_recomputed": True,
    "hidden_animation_result": "0 before zero-length range guard",
    "positive_range_expression": "Math.min(1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange)",
    "positive_range_state_transition_unchanged": True,
    "overscroll_guard_unchanged": True,
    "doze_guard_unchanged": True,
    "animating_away_guard_unchanged": True,
    "normal_range_unchanged": True,
    "font_scale_clamped": False,
    "finite_height_invariant": True,
    "nonfinite_height_policy": "NaN or infinity uses the full zero-range max, otherwise the finite current height or min height",
    "nonfinite_positive_range_fraction": "0",
    "renderer_changed": False,
}

LEGACY_EXPANSION_CONTRACT = {
    "consumer": "QuickSettingsControllerImpl.computeExpansionFraction",
    "zero_length_range_guard": "mMaxExpansionHeight - mMinExpansionHeight <= 0",
    "collapsed_outer_shade_result": "0 when mShadeExpandedFraction <= 0 or mShadeExpandedHeight <= 0",
    "expanded_outer_shade_result": "1 when mShadeExpandedFraction > 0 and mShadeExpandedHeight > 0",
    "hidden_animation_result": "0 before zero-length range guard",
    "positive_range_expression": "Math.min(1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange)",
    "normal_range_unchanged": True,
    "font_scale_clamped": False,
    "renderer_changed": False,
}

MIGRATION_PATCH_TEXT = '--- a/frameworks/base/packages/SystemUI/src/com/android/systemui/shade/QuickSettingsControllerImpl.java\n+++ b/frameworks/base/packages/SystemUI/src/com/android/systemui/shade/QuickSettingsControllerImpl.java\n@@ -836,21 +836,34 @@\n \n     /** update Qs height state */\n     void setExpansionHeight(float height) {\n-        if (mExpansionHeight == height) {\n-            return;\n-        }\n+        final boolean requestedHeightChanged = mExpansionHeight != height;\n+        final boolean wasFullyExpanded = mFullyExpanded;\n+        final boolean wasExpanded = getExpanded();\n+        int minHeight = getMinExpansionHeight();\n         int maxHeight = getMaxExpansionHeight();\n-        height = Math.min(Math.max(\n-                height, getMinExpansionHeight()), maxHeight);\n-        mFullyExpanded = height == maxHeight && maxHeight != 0;\n+        height = Math.min(Math.max(height, minHeight), maxHeight);\n+        boolean zeroLengthExpansionRange = maxHeight - minHeight <= 0;\n+        boolean shadeExpanded = mShadeExpandedFraction > 0.0f\n+                && mShadeExpandedHeight > 0.0f;\n+        boolean zeroLengthQsExpanded = zeroLengthExpansionRange && maxHeight > 0\n+                && shadeExpanded\n+                && (mShadeExpandedFraction >= 1.0f || isExpandImmediate())\n+                && !mAnimatingHiddenFromCollapsed;\n+        mFullyExpanded = maxHeight != 0 && (height == maxHeight\n+                && (!zeroLengthExpansionRange || zeroLengthQsExpanded));\n         boolean qsAnimatingAway = !mAnimatorExpand && mAnimating;\n-        if (height > getMinExpansionHeight() && !getExpanded()\n+        boolean shouldExpand = height > minHeight || zeroLengthQsExpanded;\n+        if (shouldExpand && !getExpanded()\n                 && !mStackScrollerOverscrolling\n                 && !mDozing && !qsAnimatingAway) {\n             setExpanded(true);\n-        } else if (height <= getMinExpansionHeight()\n-                && getExpanded()) {\n+        } else if (!shouldExpand && getExpanded()) {\n             setExpanded(false);\n+        }\n+        boolean stateChanged = wasFullyExpanded != mFullyExpanded\n+                || wasExpanded != getExpanded();\n+        if (!requestedHeightChanged && !stateChanged) {\n+            return;\n         }\n         mExpansionHeight = height;\n         updateExpansion();\n@@ -1149,8 +1162,12 @@\n         }\n         final float expansionRange = mMaxExpansionHeight - mMinExpansionHeight;\n         if (expansionRange <= 0.0f) {\n-            return mShadeExpandedFraction > 0.0f && mShadeExpandedHeight > 0.0f\n-                    ? 1.0f : 0.0f;\n+            boolean zeroLengthQsExpanded = mMaxExpansionHeight > 0\n+                    && mShadeExpandedFraction > 0.0f\n+                    && mShadeExpandedHeight > 0.0f\n+                    && (mShadeExpandedFraction >= 1.0f || isExpandImmediate())\n+                    && !mAnimatingHiddenFromCollapsed;\n+            return zeroLengthQsExpanded ? 1.0f : 0.0f;\n         }\n         return Math.min(\n                 1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange);\n'

V26_MIGRATION_PATCH_TEXT = '--- a/frameworks/base/packages/SystemUI/src/com/android/systemui/shade/QuickSettingsControllerImpl.java\n+++ b/frameworks/base/packages/SystemUI/src/com/android/systemui/shade/QuickSettingsControllerImpl.java\n@@ -841,7 +841,6 @@\n         final boolean wasExpanded = getExpanded();\n         int minHeight = getMinExpansionHeight();\n         int maxHeight = getMaxExpansionHeight();\n-        height = Math.min(Math.max(height, minHeight), maxHeight);\n         boolean zeroLengthExpansionRange = maxHeight - minHeight <= 0;\n         boolean shadeExpanded = mShadeExpandedFraction > 0.0f\n                 && mShadeExpandedHeight > 0.0f;\n@@ -849,6 +848,12 @@\n                 && shadeExpanded\n                 && (mShadeExpandedFraction >= 1.0f || isExpandImmediate())\n                 && !mAnimatingHiddenFromCollapsed;\n+        if (Float.isNaN(height) || Float.isInfinite(height)) {\n+            height = zeroLengthQsExpanded ? maxHeight\n+                    : (Float.isNaN(mExpansionHeight) || Float.isInfinite(mExpansionHeight)\n+                            ? minHeight : mExpansionHeight);\n+        }\n+        height = Math.min(Math.max(height, minHeight), maxHeight);\n         mFullyExpanded = maxHeight != 0 && (height == maxHeight\n                 && (!zeroLengthExpansionRange || zeroLengthQsExpanded));\n         boolean qsAnimatingAway = !mAnimatorExpand && mAnimating;\n@@ -1169,8 +1174,10 @@\n                     && !mAnimatingHiddenFromCollapsed;\n             return zeroLengthQsExpanded ? 1.0f : 0.0f;\n         }\n-        return Math.min(\n-                1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange);\n+        if (Float.isNaN(mExpansionHeight) || Float.isInfinite(mExpansionHeight)) {\n+            return 0.0f;\n+        }\n+        return Math.min(1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange);\n     }\n \n     void updateMinHeight() {\n'

MIGRATION_CONTRACT = {
    "legacy_source_after_sha256": LEGACY_SOURCE_AFTER_SHA256,
    "patch_sha256": MIGRATION_PATCH_SHA256,
    "predecessor_source_after_sha256": V26_LEGACY_SOURCE_AFTER_SHA256,
    "predecessor_patch_sha256": V26_MIGRATION_PATCH_SHA256,
    "strict": True,
}

SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-finite-qs-expansion-patch",
    "helper": "systemui-finite-qs-expansion-patch-script",
    "checkout_report": "systemui-finite-qs-expansion-patch-report",
    "exported_report": "systemui-finite-qs-expansion-patch-report-export",
}

_HUNK_HEADER = re.compile(
    r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(?: .*)?$"
)


class PatchError(RuntimeError):
    """Raised when the pinned finite-expansion source contract fails."""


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


def validate_unified_patch_hunks(patch_path: Path) -> None:
    """Reject malformed hunk counts before invoking platform patch tooling."""

    try:
        lines = patch_path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as error:
        raise PatchError(f"could not read finite-expansion patch: {error}") from error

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
                "finite-expansion patch hunk line count mismatch: "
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
                raise PatchError(f"malformed finite-expansion patch hunk header: {line}")
            active = (
                int(match.group(1)),
                int(match.group(2) or "1"),
                int(match.group(3)),
                int(match.group(4) or "1"),
            )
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
            raise PatchError(f"malformed finite-expansion patch hunk body line: {line!r}")
    finish_hunk()
    if hunk_count == 0:
        raise PatchError("finite-expansion patch contains no unified-diff hunk")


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
        raise PatchError(f"could not execute finite-expansion patch: {error}") from error
    if result.returncode != 0:
        output = result.stdout.decode("utf-8", "replace").strip()
        phase = "dry-run" if dry_run else "application"
        raise PatchError(
            f"SystemUI finite QS expansion patch {phase} failed: {output[-4000:]}"
        )


def _verify_archive(relative: Path, expected: str, description: str, source_root: Path) -> Path:
    archive = source_root / relative
    require_regular(archive, description)
    observed_archive = sha256_bytes(archive.read_bytes())
    if observed_archive != expected:
        raise PatchError(
            f"{description} hash changed: {observed_archive}, expected {expected}"
        )
    return archive


def _write_migration_patch(raw: Path, name: str, text: str, expected: str) -> Path:
    migration_path = raw / name
    migration_path.write_text(text, encoding="utf-8")
    require_regular(migration_path, f"SystemUI finite QS expansion {name}")
    validate_unified_patch_hunks(migration_path)
    observed = sha256_bytes(migration_path.read_bytes())
    if observed != expected:
        raise PatchError(
            f"SystemUI finite QS expansion {name} hash changed: "
            f"{observed}, expected {expected}"
        )
    return migration_path


def apply_patch_sequence(root: Path, patch_paths: tuple[Path, ...], *, dry_run: bool) -> None:
    """Validate a multi-step migration in isolation before touching the checkout."""
    if not dry_run:
        for patch_path in patch_paths:
            apply_patch_command(root, patch_path, dry_run=False)
        return
    with tempfile.TemporaryDirectory(prefix="finite-qs-migration-check-") as raw:
        check_root = Path(raw)
        source = root / SYSTEMUI_PROJECT / SOURCE_FILE
        check_source = check_root / SYSTEMUI_PROJECT / SOURCE_FILE
        check_source.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, check_source)
        for patch_path in patch_paths:
            apply_patch_command(check_root, patch_path, dry_run=False)


def apply_v26_migration_patch_command(root: Path, *, dry_run: bool) -> None:
    """Apply the immutable V26 after-state to the finite-height successor."""
    source_root = Path(__file__).resolve().parents[2]
    _verify_archive(
        V26_LEGACY_PATCH_ARCHIVE_RELATIVE,
        V26_LEGACY_PATCH_SHA256,
        "legacy V26 patch archive",
        source_root,
    )
    _verify_archive(
        V26_LEGACY_HELPER_ARCHIVE_RELATIVE,
        V26_LEGACY_HELPER_SHA256,
        "legacy V26 helper archive",
        source_root,
    )
    _verify_archive(
        V26_LEGACY_PROVENANCE_ARCHIVE_RELATIVE,
        V26_LEGACY_PROVENANCE_SHA256,
        "legacy V26 provenance archive",
        source_root,
    )
    with tempfile.TemporaryDirectory(prefix="finite-qs-v26-migration-") as raw:
        migration_path = _write_migration_patch(
            Path(raw), "v26-to-successor.patch", V26_MIGRATION_PATCH_TEXT,
            V26_MIGRATION_PATCH_SHA256,
        )
        apply_patch_sequence(root, (migration_path,), dry_run=dry_run)


def apply_v25_migration_patch_command(root: Path, *, dry_run: bool) -> None:
    """Apply the immutable V25 after-state through V26 to the successor."""
    source_root = Path(__file__).resolve().parents[2]
    _verify_archive(
        LEGACY_PATCH_ARCHIVE_RELATIVE,
        LEGACY_PATCH_SHA256,
        "legacy V25 patch archive",
        source_root,
    )
    _verify_archive(
        LEGACY_PROVENANCE_ARCHIVE_RELATIVE,
        LEGACY_PROVENANCE_SHA256,
        "legacy V25 provenance archive",
        source_root,
    )
    with tempfile.TemporaryDirectory(prefix="finite-qs-migration-") as raw:
        raw_path = Path(raw)
        v25_path = _write_migration_patch(
            raw_path, "v25-to-v26.patch", MIGRATION_PATCH_TEXT, MIGRATION_PATCH_SHA256
        )
        v26_path = _write_migration_patch(
            raw_path, "v26-to-successor.patch", V26_MIGRATION_PATCH_TEXT,
            V26_MIGRATION_PATCH_SHA256,
        )
        apply_patch_sequence(root, (v25_path, v26_path), dry_run=dry_run)


def write_report(report_path: Path, record: dict[str, object]) -> None:
    if report_path.is_symlink() or (report_path.exists() and not report_path.is_file()):
        raise PatchError(f"refusing a non-regular finite-expansion report: {report_path}")
    report_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", dir=report_path.parent, prefix=f".{report_path.name}.", delete=False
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
    require_regular(patch_path, "SystemUI finite QS expansion source patch")
    validate_unified_patch_hunks(patch_path)
    observed_patch = sha256_bytes(patch_path.read_bytes())
    if observed_patch != PATCH_SHA256:
        raise PatchError(
            "SystemUI finite QS expansion source patch hash changed: "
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

    observed_before = sha256_bytes(source_path.read_bytes())
    if observed_before == SOURCE_BEFORE_SHA256:
        apply_patch_command(aosp_root, patch_path, dry_run=True)
        apply_patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
    elif observed_before == LEGACY_SOURCE_AFTER_SHA256:
        apply_v25_migration_patch_command(aosp_root, dry_run=True)
        apply_v25_migration_patch_command(aosp_root, dry_run=False)
        status = "migrated_legacy_after"
    elif observed_before == V26_LEGACY_SOURCE_AFTER_SHA256:
        apply_v26_migration_patch_command(aosp_root, dry_run=True)
        apply_v26_migration_patch_command(aosp_root, dry_run=False)
        status = "migrated_v26_after"
    elif observed_before == SOURCE_AFTER_SHA256:
        status = "already_applied"
    else:
        raise PatchError(
            "SystemUI QuickSettingsControllerImpl.java has an unknown working-tree state: "
            + json.dumps(
                {
                    "observed": observed_before,
                    "expected_before": SOURCE_BEFORE_SHA256,
                    "accepted_legacy_after": LEGACY_SOURCE_AFTER_SHA256,
                    "accepted_v26_after": V26_LEGACY_SOURCE_AFTER_SHA256,
                    "expected_after": SOURCE_AFTER_SHA256,
                },
                sort_keys=True,
            )
        )

    observed_after = sha256_bytes(source_path.read_bytes())
    if observed_after != SOURCE_AFTER_SHA256:
        raise PatchError(
            "SystemUI finite QS expansion source hash after patch does not match the "
            f"reviewed after-state: {observed_after}, expected {SOURCE_AFTER_SHA256}"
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
        "contract": EXPANSION_CONTRACT,
        "migration": MIGRATION_CONTRACT,
        "source_inventory_roles": SOURCE_INVENTORY_ROLES,
        "runtime_verified": False,
    }
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Apply the pinned Android 16 r4 finite Quick Settings expansion patch."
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
    except (OSError, PatchError) as error:
        raise SystemExit(f"systemui-finite-qs-expansion: error: {error}") from error
    print(f"status={record['status']}")
    print(f"source_revision={record['source_project_revision']}")
    print(f"patch_sha256={PATCH_SHA256}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
