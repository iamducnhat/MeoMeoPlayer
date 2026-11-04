from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "GuestOS/systemui/apply-continuous-corners-patch.py"
VOLUME_HELPER = ROOT / "GuestOS/systemui/patch-volume-panel.py"
COMPACT_HELPER = ROOT / "GuestOS/systemui/apply-compact-notification-width-patch.py"
COMPACT_QS_HELPER = ROOT / "GuestOS/systemui/apply-compact-qs-patch.py"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch"
LEGACY_PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners-v1.patch"
V12_LEGACY_PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners-v12.patch"
PROVENANCE = ROOT / "GuestOS/systemui/provenance/android-16.0.0_r4-continuous-corners.json"
GEOMETRY = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"
PATH_ADAPTER = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"


def load_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load module: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_helper():
    return load_module(HELPER, "continuous_corners_patch")


def init_project(root: Path, files: dict[str, bytes]) -> tuple[Path, str]:
    project = root / "frameworks/base"
    for relative, data in files.items():
        path = project / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
    subprocess.run(
        ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
        check=True,
    )
    subprocess.run(
        ["git", "-C", str(project), "config", "user.name", "Pinned AOSP fixture"],
        check=True,
    )
    subprocess.run(["git", "-C", str(project), "add", "."], check=True)
    subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "r4 fixture"], check=True)
    revision = subprocess.check_output(
        ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
    ).strip()
    return project, revision


def synthetic_patch() -> bytes:
    return (
        b"diff --git a/frameworks/base/packages/SystemUI/CornerOne.java "
        b"b/frameworks/base/packages/SystemUI/CornerOne.java\n"
        b"--- a/frameworks/base/packages/SystemUI/CornerOne.java\n"
        b"+++ b/frameworks/base/packages/SystemUI/CornerOne.java\n"
        b"@@ -1 +1 @@\n"
        b"-base-one\n"
        b"+after-one\n"
        b"diff --git a/frameworks/base/packages/SystemUI/CornerTwo.java "
        b"b/frameworks/base/packages/SystemUI/CornerTwo.java\n"
        b"--- a/frameworks/base/packages/SystemUI/CornerTwo.java\n"
        b"+++ b/frameworks/base/packages/SystemUI/CornerTwo.java\n"
        b"@@ -1 +1 @@\n"
        b"-base-two\n"
        b"+after-two\n"
    )


class ContinuousCornersPatchTests(unittest.TestCase):
    def test_interrupted_precompact_qs_tuple_matches_observed_fixture(self) -> None:
        helper = load_helper()
        fixture = json.loads((ROOT / "Tests/GuestOS/fixtures/systemui-corners-interrupted-v23.json").read_text())
        self.assertEqual(fixture["source_revision"], helper.SYSTEMUI_PROJECT_REVISION)
        expected = {row["path"]: row["sha256"] for row in fixture["source_files"]}
        self.assertEqual(len(expected), 11)
        self.assertEqual(expected, {
            str(helper.SYSTEMUI_PROJECT / path): sha
            for path, sha in helper.INTERRUPTED_PRECOMPACT_QS_SOURCE_SHA256.items()
        })

    def test_interrupted_precompact_qs_noop_reentry_and_drift_rejection(self) -> None:
        helper = load_helper()
        footer = Path("packages/SystemUI/Footer.kt")
        tile = Path("packages/SystemUI/Tile.kt")
        shape = Path("packages/SystemUI/Shape.kt")
        files = {str(footer): b"footer-successor\n", str(tile): b"pristine-tile\n"}
        state = {Path(name): hashlib.sha256(data).hexdigest() for name, data in files.items()}
        state[shape] = None
        with tempfile.TemporaryDirectory(prefix="meomeo-corners-interrupted-") as raw:
            root = Path(raw)
            project, revision = init_project(root, files)
            patch = root / "unused.patch"
            patch.write_bytes(b"")
            overrides = {
                "SYSTEMUI_PROJECT_REVISION": revision,
                "PATCH_SHA256": hashlib.sha256(b"").hexdigest(),
                "SOURCE_FILES": {path: {"before": hashlib.sha256(b"other-base").hexdigest(), "after": hashlib.sha256(b"after").hexdigest()} for path in state},
                "INTERRUPTED_PRECOMPACT_QS_SOURCE_SHA256": state,
            }
            original = {name: getattr(helper, name) for name in overrides}
            try:
                for name, value in overrides.items():
                    setattr(helper, name, value)
                report = root / "restore.json"
                for _ in range(2):
                    result = helper.restore_composed_preimage(root, report=report, dry_run=False, supplied_patch_path=patch)
                    self.assertEqual(result["status"], "not_applied")
                    self.assertEqual(result["restore"]["source_state"], helper.INTERRUPTED_PRECOMPACT_QS_STATE)
                    self.assertFalse(result["restore"]["reverse"])
                    self.assertEqual({row["path"]: row["sha256"] for row in result["source_files"]}, {str(helper.SYSTEMUI_PROJECT / path): sha for path, sha in state.items()})
                    for name, data in files.items():
                        self.assertEqual((project / name).read_bytes(), data)
                    self.assertFalse((project / shape).exists())
                retained_report = report.read_bytes()
                (project / tile).write_bytes(b"unknown-tile\n")
                with self.assertRaisesRegex(helper.PatchError, "unknown or mixed"):
                    helper.restore_composed_preimage(root, report=report, dry_run=False, supplied_patch_path=patch)
                self.assertEqual((project / tile).read_bytes(), b"unknown-tile\n")
                self.assertEqual(report.read_bytes(), retained_report)
            finally:
                for name, value in original.items():
                    setattr(helper, name, value)

    def test_git_patch_hunk_positions_remain_consistent_after_insertions(self) -> None:
        # Apple patch accepted the former hand-written ranges, while GNU 2.7.6
        # rejected later notification hunks. Check the generated metadata too.
        paths = []
        delta = 0
        for line in PATCH.read_text(encoding="utf-8").splitlines():
            if line.startswith("diff --git "):
                paths.append(line.split(" b/", 1)[1])
                delta = 0
            elif line.startswith("@@"):
                match = re.fullmatch(
                    r"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@.*", line
                )
                self.assertIsNotNone(match, line)
                old_start, old_count, new_start, new_count = (
                    int(match[1]), int(match[2] or 1),
                    int(match[3]), int(match[4] or 1),
                )
                if old_count and new_count:
                    self.assertEqual(new_start, old_start + delta, line)
                delta += new_count - old_count
        self.assertEqual(len(paths), 11)
        self.assertEqual(len(paths), len(set(paths)))

    def test_provenance_binds_patch_and_canonical_geometry(self) -> None:
        helper = load_helper()
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), helper.PATCH_SHA256)
        record = json.loads(PROVENANCE.read_text(encoding="utf-8"))
        self.assertEqual(record["patch"]["sha256"], helper.PATCH_SHA256)
        self.assertEqual(hashlib.sha256(LEGACY_PATCH.read_bytes()).hexdigest(), helper.LEGACY_PATCH_SHA256)
        self.assertEqual(
            hashlib.sha256(V12_LEGACY_PATCH.read_bytes()).hexdigest(),
            helper.V12_LEGACY_PATCH_SHA256,
        )
        self.assertEqual(
            record["composition"]["restore_api"]["legacy_continuous_postimage_patch"],
            {
                "path": str(helper.LEGACY_PATCH_RELATIVE),
                "sha256": helper.LEGACY_PATCH_SHA256,
                "reverse_fuzz": 0,
                "migration": "reverse_to_composed_preimage_then_apply_current_patch",
            },
        )
        self.assertEqual(
            record["composition"]["restore_api"]["legacy_continuous_postimage_patches"],
            [
                {
                    "state": helper.LEGACY_CONTINUOUS_POSTIMAGE_STATE,
                    "path": str(helper.LEGACY_PATCH_RELATIVE),
                    "sha256": helper.LEGACY_PATCH_SHA256,
                    "reverse_fuzz": 0,
                    "migration": "reverse_to_composed_preimage_then_apply_current_patch",
                },
                {
                    "state": helper.LEGACY_CONTINUOUS_POSTIMAGE_V12_STATE,
                    "path": str(helper.V12_LEGACY_PATCH_RELATIVE),
                    "sha256": helper.V12_LEGACY_PATCH_SHA256,
                    "reverse_fuzz": 0,
                    "migration": "reverse_to_composed_preimage_then_apply_current_patch",
                },
            ],
        )
        self.assertEqual(
            hashlib.sha256(GEOMETRY.read_bytes()).hexdigest(),
            record["geometry"]["geometry_sha256"],
        )
        self.assertEqual(
            hashlib.sha256(PATH_ADAPTER.read_bytes()).hexdigest(),
            record["geometry"]["path_adapter_sha256"],
        )
        self.assertFalse(record["source_scope"]["full_activity_clip"])
        self.assertFalse(record["source_scope"]["touch_target_changes"])
        boundaries = record["animation_boundaries"]
        self.assertEqual(
            {(entry["path"], entry["method"]) for entry in boundaries},
            {
                (
                    "frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/ui/"
                    "MeoMeoContinuousCornerShape.kt",
                    "createOutline",
                ),
                (
                    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/"
                    "ExpandableOutlineView.java",
                    "getClipPath",
                ),
                (
                    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/"
                    "NotificationBackgroundView.java",
                    "setRadius",
                ),
                (
                    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/"
                    "NotificationBackgroundView.java",
                    "updateBackgroundRadii",
                ),
                (
                    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/"
                    "NotificationBackgroundView.java",
                    "updateFocusOverlayRadii",
                ),
                (
                    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
                    "NotificationStackScrollLayout.java",
                    "setClippingShape",
                ),
                (
                    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
                    "NotificationStackScrollLayout.java",
                    "setNegativeClippingShape",
                ),
                (
                    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
                    "NotificationStackScrollLayout.java",
                    "updateRoundedClipPath",
                ),
            },
        )
        for entry in boundaries:
            self.assertEqual(entry["sanitizer"], "sanitizeAnimatedCornerRadius")
            self.assertEqual(entry["finite_policy"], "preserve")
            self.assertEqual(entry["negative_policy"], "clamp_to_zero")
            self.assertEqual(entry["non_finite_policy"], "clamp_to_zero")
            self.assertTrue(entry["raw_animation_inputs_preserved"])
            self.assertTrue(entry["strict_geometry_contract_preserved"])

        volume = load_module(VOLUME_HELPER, "volume_panel_patch")
        compact = load_module(COMPACT_HELPER, "compact_notification_width_patch")
        compact_qs = load_module(COMPACT_QS_HELPER, "compact_qs_patch")
        composition = record["composition"]
        self.assertEqual(
            composition["required_order"],
            [
                "volume-panel-accessibility",
                "compact-qs",
                "compact-notification-width",
                "continuous-corners",
            ],
        )
        preimages = {entry["path"]: entry for entry in composition["reviewed_preimages"]}
        media_path = (
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
            "volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"
        )
        stack_path = (
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/"
            "stack/NotificationStackScrollLayout.java"
        )
        self.assertEqual(preimages[media_path]["sha256"], volume.MEDIA_OUTPUT_PATCHED_SHA256)
        self.assertEqual(preimages[stack_path]["sha256"], compact.SOURCE_AFTER_SHA256)
        tile_path = (
            "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
            "infinitegrid/Tile.kt"
        )
        tile_relative = next(
            path for path in compact_qs.SOURCE_FILES if path.name == "Tile.kt"
        )
        self.assertEqual(
            preimages[tile_path]["sha256"],
            compact_qs.SOURCE_FILES[tile_relative]["after_sha256"],
        )
        self.assertEqual(
            preimages[tile_path]["continuous_corner_postimage_sha256"],
            load_helper().SOURCE_FILES[tile_relative]["after"],
        )
        self.assertEqual(
            composition["volume_panel_root"]["postimage_sha256"],
            volume.ROOT_PATCHED_SHA256,
        )
        self.assertEqual(
            composition["volume_panel_root"]["path"],
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
            "volume/panel/ui/composable/VolumePanelRoot.kt",
        )
        self.assertEqual(composition["restore_api"]["command"], "--restore-composed-preimage")
        self.assertEqual(composition["restore_api"]["reverse_fuzz"], 0)
        self.assertEqual(composition["restore_api"]["unknown_or_mixed_state"], "reject")
        self.assertTrue(composition["unknown_preimages_rejected"])
        self.assertEqual(
            composition["restore_api"]["legacy_composed_preimage_state"],
            helper.LEGACY_COMPOSED_PREIMAGE_STATE,
        )
        accepted_states = composition["restore_api"]["accepted_source_states"]
        self.assertEqual(
            accepted_states["legacy_composed_preimage_v1"],
            [
                {
                    "path": str(helper.SYSTEMUI_PROJECT / relative),
                    "sha256": digest,
                }
                for relative, digest in helper.LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256.items()
            ],
        )
        self.assertEqual(
            accepted_states["upstream_pristine_preimage_v1"],
            [
                {
                    "path": str(helper.SYSTEMUI_PROJECT / relative),
                    "sha256": digest,
                }
                for relative, digest in helper.UPSTREAM_BASE_SOURCE_SHA256.items()
            ],
        )
        self.assertEqual(
            accepted_states[helper.LEGACY_CONTINUOUS_POSTIMAGE_STATE],
            [
                {
                    "path": str(helper.SYSTEMUI_PROJECT / relative),
                    "sha256": digest,
                }
                for relative, digest in helper.LEGACY_CONTINUOUS_POSTIMAGE_SOURCE_SHA256.items()
            ],
        )
        self.assertEqual(
            accepted_states[helper.LEGACY_CONTINUOUS_POSTIMAGE_V12_STATE],
            [
                {
                    "path": str(helper.SYSTEMUI_PROJECT / relative),
                    "sha256": digest,
                }
                for relative, digest in helper.LEGACY_CONTINUOUS_POSTIMAGE_V12_SOURCE_SHA256.items()
            ],
        )
        self.assertEqual(
            composition["restore_api"]["legacy_continuous_postimage_patch"],
            {
                "path": str(helper.LEGACY_PATCH_RELATIVE),
                "sha256": helper.LEGACY_PATCH_SHA256,
                "reverse_fuzz": 0,
                "migration": "reverse_to_composed_preimage_then_apply_current_patch",
            },
        )

    def test_real_patch_is_scoped_to_declared_systemui_surfaces(self) -> None:
        payload = PATCH.read_text(encoding="utf-8")
        allowed_prefixes = (
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/",
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/volume/",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/",
            "frameworks/base/packages/SystemUI/src/dev/meomeoplayer/ui/",
        )
        paths = [
            line.split()[2][2:]
            for line in payload.splitlines()
            if line.startswith("diff --git a/")
        ]
        self.assertEqual(len(paths), 11)
        self.assertTrue(all(path.startswith(allowed_prefixes) for path in paths), paths)
        self.assertNotIn("setClipToOutline", payload)
        self.assertNotIn("dispatchTouchEvent", payload)
        self.assertNotIn("fontScale", payload)

    def test_notification_animation_radius_is_sanitized_at_every_boundary(self) -> None:
        payload = PATCH.read_text(encoding="utf-8")

        def section(path: str, next_path: str) -> str:
            return payload.split(f"diff --git a/{path}", 1)[1].split(
                f"diff --git a/{next_path}", 1
            )[0]

        compose = section(
            "frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/ui/MeoMeoContinuousCornerShape.kt",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/Tile.kt",
        )
        self.assertIn("+private fun sanitizeAnimatedCornerRadius(value: Float): Float =", compose)
        self.assertEqual(compose.count("+            sanitizeAnimatedCornerRadius("), 4)

        expandable = section(
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/ExpandableOutlineView.java",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationBackgroundView.java",
        )
        self.assertIn("+    private static float sanitizeAnimatedCornerRadius(float value)", expandable)
        self.assertEqual(expandable.count("+                        sanitizeAnimatedCornerRadius("), 4)
        self.assertNotIn(
            "+                        topRoundness, topRoundness, bottomRoundness, bottomRoundness));",
            expandable,
        )

        background = section(
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationBackgroundView.java",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/NotificationStackScrollLayout.java",
        )
        self.assertIn("+    private static float sanitizeAnimatedCornerRadius(float value)", background)
        self.assertIn(
            "+    private final float[] mSanitizedCornerRadii = new float[8];",
            background,
        )
        self.assertIn("+                sanitizeAnimatedCornerRadius(topRoundness),", background)
        self.assertIn("+                sanitizeAnimatedCornerRadius(bottomRoundness));", background)
        self.assertIn("+     * Animation roundness may briefly overshoot below zero", background)
        self.assertIn("mCornerRadii[5] = bottomRoundness;", background)
        self.assertIn("mCornerRadii[7] = bottomRoundness;", background)
        self.assertIn(
            "+            mSanitizedCornerRadii[i] = sanitizeAnimatedCornerRadius(mCornerRadii[i]);",
            background,
        )
        self.assertIn(
            "+                gradientDrawable.setCornerRadii(mSanitizedCornerRadii);",
            background,
        )
        self.assertIn(
            "+            mFocusOverlayCornerRadii[i] = sanitizeAnimatedCornerRadius(",
            background,
        )
        self.assertNotIn(
            "+                topRoundness, topRoundness, bottomRoundness, bottomRoundness);",
            background,
        )
        self.assertNotIn("+                gradientDrawable.setCornerRadii(mCornerRadii);", background)
        self.assertNotIn(
            "+            mFocusOverlayCornerRadii[i] = Math.max(0, mCornerRadii[i] - mFocusOverlayStroke);",
            background,
        )

        stack = section(
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/NotificationStackScrollLayout.java",
            "frameworks/base/packages/SystemUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java",
        )
        self.assertIn("+    private static float sanitizeAnimatedCornerRadius(float value)", stack)
        self.assertEqual(stack.count("+                            sanitizeAnimatedCornerRadius("), 8)
        self.assertEqual(stack.count("+                        sanitizeAnimatedCornerRadius("), 4)
        self.assertNotIn(
            "+                            shape.getTopRadius(), shape.getTopRadius(),",
            stack,
        )
        self.assertNotIn(
            "+                            topRadius, topRadius, bottomRadius, bottomRadius));",
            stack,
        )
        self.assertNotIn(
            "+                        mRoundedClipCornerRadii[0], mRoundedClipCornerRadii[2],",
            stack,
        )
        geometry = GEOMETRY.read_text(encoding="utf-8")
        self.assertIn("private static float nonNegativeFinite", geometry)
        self.assertIn("throw new IllegalArgumentException", geometry)

    def test_volume_preimage_contract_keeps_high_font_scale_layout(self) -> None:
        volume_source = VOLUME_HELPER.read_text(encoding="utf-8")
        self.assertIn("LocalDensity.current.fontScale > 1f", volume_source)
        self.assertIn("heightIn(min = 80.dp)", volume_source)
        self.assertIn("Modifier.padding(16.dp).size(48.dp)", volume_source)
        self.assertIn("modifier = Modifier.fillMaxWidth()", volume_source)
        self.assertIn('"font_clamping": False', volume_source)

        media_section = PATCH.read_text(encoding="utf-8").split(
            "diff --git a/frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
            "volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt",
            1,
        )[1].split(
            "diff --git a/frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/",
            1,
        )[0]
        self.assertIn(
            "+            shape = MeoMeoContinuousCornerShape(RoundedCornerShape(28.dp)),",
            media_section,
        )
        self.assertNotIn("-import androidx.compose.foundation.layout.height", media_section)
        self.assertNotIn("-import androidx.compose.foundation.layout.aspectRatio", media_section)
        self.assertNotIn("-                Modifier.padding(16.dp).fillMaxHeight()", media_section)

    def test_exact_patch_applies_and_resumes_through_helper(self) -> None:
        helper = load_helper()
        base = {"packages/SystemUI/CornerOne.java": b"base-one\n", "packages/SystemUI/CornerTwo.java": b"base-two\n"}
        after = {"packages/SystemUI/CornerOne.java": b"after-one\n", "packages/SystemUI/CornerTwo.java": b"after-two\n"}
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-") as raw:
            root = Path(raw)
            project, revision = init_project(root, base)
            patch = root / "continuous.patch"
            patch.write_bytes(synthetic_patch())
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_hash = helper.PATCH_SHA256
            original_files = helper.SOURCE_FILES
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
            helper.SOURCE_FILES = {
                Path(relative): {
                    "before": hashlib.sha256(base[relative]).hexdigest(),
                    "after": hashlib.sha256(after[relative]).hexdigest(),
                }
                for relative in base
            }
            try:
                first = helper.patch_tree(
                    root,
                    report=root / "receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                restore = helper.restore_composed_preimage(
                    root,
                    report=root / "restore-receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                already_preimage = helper.restore_composed_preimage(
                    root,
                    report=root / "restore-receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                second = helper.patch_tree(
                    root,
                    report=root / "receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                third = helper.patch_tree(
                    root,
                    report=root / "receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                reverse_dry_run = subprocess.run(
                    [
                        "patch",
                        "--batch",
                        "--reverse",
                        "--fuzz=0",
                        "--no-backup-if-mismatch",
                        "--dry-run",
                        "-p1",
                        "-d",
                        str(root),
                    ],
                    input=patch.read_bytes(),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    check=False,
                )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
                helper.SOURCE_FILES = original_files
            self.assertEqual(first["status"], "applied")
            self.assertEqual(restore["status"], "restored")
            self.assertEqual(already_preimage["status"], "already_preimage")
            self.assertEqual(second["status"], "applied")
            self.assertEqual(third["status"], "already_applied")
            self.assertEqual(
                reverse_dry_run.returncode,
                0,
                reverse_dry_run.stdout.decode("utf-8", "replace"),
            )
            for relative, expected in after.items():
                self.assertEqual((project / relative).read_bytes(), expected)
            self.assertEqual((root / "receipt.json").stat().st_mode & 0o777, 0o600)

    def test_mixed_state_is_rejected_before_patch_mutation(self) -> None:
        helper = load_helper()
        base = {"packages/SystemUI/CornerOne.java": b"base-one\n", "packages/SystemUI/CornerTwo.java": b"base-two\n"}
        after = {"packages/SystemUI/CornerOne.java": b"after-one\n", "packages/SystemUI/CornerTwo.java": b"after-two\n"}
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-reject-") as raw:
            root = Path(raw)
            project, revision = init_project(root, base)
            patch = root / "continuous.patch"
            patch.write_bytes(synthetic_patch())
            (project / "packages/SystemUI/CornerOne.java").write_bytes(after["packages/SystemUI/CornerOne.java"])
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_hash = helper.PATCH_SHA256
            original_files = helper.SOURCE_FILES
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
            helper.SOURCE_FILES = {
                Path(relative): {
                    "before": hashlib.sha256(base[relative]).hexdigest(),
                    "after": hashlib.sha256(after[relative]).hexdigest(),
                }
                for relative in base
            }
            try:
                with self.assertRaises(helper.PatchError):
                    helper.patch_tree(
                        root,
                        report=root / "receipt.json",
                        dry_run=False,
                        supplied_patch_path=patch,
                    )
                with self.assertRaises(helper.PatchError):
                    helper.restore_composed_preimage(
                        root,
                        report=root / "restore-receipt.json",
                        dry_run=False,
                        supplied_patch_path=patch,
                    )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
                helper.SOURCE_FILES = original_files
            self.assertEqual(
                (project / "packages/SystemUI/CornerTwo.java").read_bytes(),
                base["packages/SystemUI/CornerTwo.java"],
            )
            self.assertFalse((root / "receipt.json").exists())

    def test_footer_successor_is_restored_and_reapplied_without_losing_footer_edit(self) -> None:
        """Replay continuous-corners after its exact footer successor state.

        The footer edit changes a line outside the continuous-corners hunk. This
        models the real successor contract: restoring the continuous patch must
        retain the footer change, then applying the continuous patch again must
        produce the exact footer postimage for the next helper.
        """
        helper = load_helper()
        footer_relative = Path("packages/SystemUI/FooterActions.kt")
        second_relative = Path("packages/SystemUI/CornerTwo.java")
        base = {
            footer_relative.as_posix(): b"header\nbase-line\nfooter\n",
            second_relative.as_posix(): b"base-two\n",
        }
        continuous = {
            footer_relative.as_posix(): b"header\ncontinuous-line\nfooter\n",
            second_relative.as_posix(): b"after-two\n",
        }
        footer_post = {
            footer_relative.as_posix(): b"header\ncontinuous-line\nfooter-after\n",
            second_relative.as_posix(): continuous[second_relative.as_posix()],
        }
        footer_composed = {
            footer_relative.as_posix(): b"header\nbase-line\nfooter-after\n",
            second_relative.as_posix(): base[second_relative.as_posix()],
        }
        patch = (
            b"diff --git a/frameworks/base/packages/SystemUI/FooterActions.kt b/frameworks/base/packages/SystemUI/FooterActions.kt\n"
            b"--- a/frameworks/base/packages/SystemUI/FooterActions.kt\n"
            b"+++ b/frameworks/base/packages/SystemUI/FooterActions.kt\n"
            b"@@ -2 +2 @@\n"
            b"-base-line\n"
            b"+continuous-line\n"
            b"diff --git a/frameworks/base/packages/SystemUI/CornerTwo.java b/frameworks/base/packages/SystemUI/CornerTwo.java\n"
            b"--- a/frameworks/base/packages/SystemUI/CornerTwo.java\n"
            b"+++ b/frameworks/base/packages/SystemUI/CornerTwo.java\n"
            b"@@ -1 +1 @@\n"
            b"-base-two\n"
            b"+after-two\n"
        )
        footer_patch = (
            b"diff --git a/packages/SystemUI/FooterActions.kt b/packages/SystemUI/FooterActions.kt\n"
            b"--- a/packages/SystemUI/FooterActions.kt\n"
            b"+++ b/packages/SystemUI/FooterActions.kt\n"
            b"@@ -3 +3 @@\n"
            b"-footer\n"
            b"+footer-after\n"
        )
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-footer-successor-") as raw:
            root = Path(raw)
            project, revision = init_project(root, base)
            current_patch = root / "continuous.patch"
            current_patch.write_bytes(patch)
            successor_patch = root / "footer.patch"
            successor_patch.write_bytes(footer_patch)
            original = {
                "revision": helper.SYSTEMUI_PROJECT_REVISION,
                "patch_hash": helper.PATCH_SHA256,
                "source_files": helper.SOURCE_FILES,
                "footer_relative": helper.FOOTER_SOURCE_RELATIVE,
                "footer_post_state": helper.FOOTER_SUCCESSOR_POSTIMAGE_STATE,
                "footer_composed_state": helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE,
                "footer_post_hash": helper.FOOTER_SUCCESSOR_POSTIMAGE_SHA256,
                "footer_composed_hash": helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SHA256,
                "footer_post_sources": helper.FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256,
                "footer_composed_sources": helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256,
            }
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
            helper.SOURCE_FILES = {
                Path(relative): {
                    "before": hashlib.sha256(base[relative]).hexdigest(),
                    "after": hashlib.sha256(continuous[relative]).hexdigest(),
                }
                for relative in base
            }
            helper.FOOTER_SOURCE_RELATIVE = footer_relative
            helper.FOOTER_SUCCESSOR_POSTIMAGE_STATE = "test_footer_successor_postimage"
            helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE = "test_footer_successor_composed"
            helper.FOOTER_SUCCESSOR_POSTIMAGE_SHA256 = hashlib.sha256(
                footer_post[footer_relative.as_posix()]
            ).hexdigest()
            helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SHA256 = hashlib.sha256(
                footer_composed[footer_relative.as_posix()]
            ).hexdigest()
            helper.FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256 = {
                Path(relative): hashlib.sha256(data).hexdigest()
                for relative, data in footer_post.items()
            }
            helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256 = {
                Path(relative): hashlib.sha256(data).hexdigest()
                for relative, data in footer_composed.items()
            }
            try:
                applied = helper.patch_tree(
                    root,
                    report=root / "continuous.json",
                    dry_run=False,
                    supplied_patch_path=current_patch,
                )
                subprocess.run(
                    ["git", "-C", str(project), "apply", "-p1", str(successor_patch)],
                    check=True,
                )
                restored = helper.restore_composed_preimage(
                    root,
                    report=root / "restore.json",
                    dry_run=False,
                    supplied_patch_path=current_patch,
                )
                reapplied = helper.patch_tree(
                    root,
                    report=root / "continuous-second.json",
                    dry_run=False,
                    supplied_patch_path=current_patch,
                )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original["revision"]
                helper.PATCH_SHA256 = original["patch_hash"]
                helper.SOURCE_FILES = original["source_files"]
                helper.FOOTER_SOURCE_RELATIVE = original["footer_relative"]
                helper.FOOTER_SUCCESSOR_POSTIMAGE_STATE = original["footer_post_state"]
                helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE = original["footer_composed_state"]
                helper.FOOTER_SUCCESSOR_POSTIMAGE_SHA256 = original["footer_post_hash"]
                helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SHA256 = original["footer_composed_hash"]
                helper.FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256 = original["footer_post_sources"]
                helper.FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256 = original["footer_composed_sources"]
            self.assertEqual(applied["status"], "applied")
            self.assertEqual(restored["status"], "restored")
            self.assertEqual(restored["restore"]["source_state"], "test_footer_successor_postimage")
            self.assertEqual(reapplied["status"], "applied")
            self.assertEqual((project / footer_relative).read_bytes(), footer_post[footer_relative.as_posix()])
            self.assertEqual((project / second_relative).read_bytes(), footer_post[second_relative.as_posix()])
            self.assertEqual(
                restored["source_files"][0]["sha256"],
                hashlib.sha256(footer_composed[footer_relative.as_posix()]).hexdigest(),
            )

    def test_named_legacy_composed_preimage_is_noop_then_replays(self) -> None:
        helper = load_helper()
        base = {
            "packages/SystemUI/CornerOne.java": b"composed-preimage-one\n",
            "packages/SystemUI/CornerTwo.java": b"composed-preimage-two\n",
        }
        legacy = {
            "packages/SystemUI/CornerOne.java": b"legacy-volume-one\n",
            "packages/SystemUI/CornerTwo.java": b"legacy-notification-two\n",
        }
        after = {
            "packages/SystemUI/CornerOne.java": b"continuous-after-one\n",
            "packages/SystemUI/CornerTwo.java": b"continuous-after-two\n",
        }
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-legacy-") as raw:
            root = Path(raw)
            project, revision = init_project(root, base)
            for relative, data in legacy.items():
                (project / relative).write_bytes(data)
            patch = root / "continuous.patch"
            patch.write_bytes(
                (
                    synthetic_patch()
                    .replace(b"base-one\n", b"composed-preimage-one\n")
                    .replace(b"after-one\n", b"continuous-after-one\n")
                    .replace(b"base-two\n", b"composed-preimage-two\n")
                    .replace(b"after-two\n", b"continuous-after-two\n")
                )
            )
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_hash = helper.PATCH_SHA256
            original_files = helper.SOURCE_FILES
            original_upstream = helper.UPSTREAM_BASE_SOURCE_SHA256
            original_legacy = helper.LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
            helper.SOURCE_FILES = {
                Path(relative): {
                    "before": hashlib.sha256(base[relative]).hexdigest(),
                    "after": hashlib.sha256(after[relative]).hexdigest(),
                }
                for relative in base
            }
            helper.UPSTREAM_BASE_SOURCE_SHA256 = {
                Path(relative): hashlib.sha256(base[relative]).hexdigest()
                for relative in base
            }
            helper.LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256 = {
                Path(relative): hashlib.sha256(legacy[relative]).hexdigest()
                for relative in legacy
            }
            try:
                restore_legacy = helper.restore_composed_preimage(
                    root,
                    report=root / "restore-legacy.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                # This models the compact-QS/notification migration between
                # the restore preflight and the new continuous-corners stage.
                for relative, data in base.items():
                    (project / relative).write_bytes(data)
                applied = helper.patch_tree(
                    root,
                    report=root / "receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                restored = helper.restore_composed_preimage(
                    root,
                    report=root / "restore-current.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                reapplied = helper.patch_tree(
                    root,
                    report=root / "receipt-second.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
                helper.SOURCE_FILES = original_files
                helper.UPSTREAM_BASE_SOURCE_SHA256 = original_upstream
                helper.LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256 = original_legacy
            self.assertEqual(restore_legacy["status"], "not_applied")
            self.assertEqual(
                restore_legacy["restore"]["source_state"],
                helper.LEGACY_COMPOSED_PREIMAGE_STATE,
            )
            self.assertEqual(applied["status"], "applied")
            self.assertEqual(restored["status"], "restored")
            self.assertEqual(reapplied["status"], "applied")
            for relative, data in after.items():
                self.assertEqual((project / relative).read_bytes(), data)

    def test_actual_v1_postimage_migrates_to_current_postimage(self) -> None:
        """Replay the pinned V1 patch backwards, then apply the current patch.

        The source fixture is the exact V11 continuous-corners postimage. Set
        ``MEOMEO_SYSTEMUI_V1_FIXTURE`` to its ``frameworks/base`` directory
        to run this read-only integration proof. The fixture is copied into a
        disposable Git checkout so all eleven source hashes and real patch
        context are exercised; without the environment variable this test
        skips rather than depending on a developer-specific path.
        """
        helper = load_helper()
        fixture_value = os.environ.get("MEOMEO_SYSTEMUI_V1_FIXTURE")
        if not fixture_value:
            self.skipTest(
                "set MEOMEO_SYSTEMUI_V1_FIXTURE for the V11 source integration fixture"
            )
        historical_root = Path(fixture_value).expanduser()
        if historical_root.name != "base" and (historical_root / "frameworks/base").is_dir():
            historical_root = historical_root / "frameworks/base"
        if not historical_root.is_dir():
            self.skipTest(f"the V11 source fixture is unavailable: {historical_root}")
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-v1-migration-") as raw:
            root = Path(raw)
            files: dict[str, bytes] = {}
            for relative in helper.SOURCE_FILES:
                source = historical_root / relative
                self.assertTrue(source.is_file(), f"missing V1 source fixture: {source}")
                files[relative.as_posix()] = source.read_bytes()
            project, revision = init_project(root, files)
            current_patch = root / "current.patch"
            current_patch.write_bytes(PATCH.read_bytes())
            legacy_patch = root / "legacy.patch"
            legacy_patch.write_bytes(LEGACY_PATCH.read_bytes())
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_hash = helper.PATCH_SHA256
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
            try:
                migrated = helper.restore_composed_preimage(
                    root,
                    report=root / "restore.json",
                    dry_run=False,
                    supplied_patch_path=current_patch,
                    supplied_legacy_patch_path=legacy_patch,
                )
                applied = helper.patch_tree(
                    root,
                    report=root / "current.json",
                    dry_run=False,
                    supplied_patch_path=current_patch,
                )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
            self.assertEqual(migrated["status"], "migrated")
            self.assertEqual(
                migrated["restore"]["source_state"],
                helper.LEGACY_CONTINUOUS_POSTIMAGE_STATE,
            )
            self.assertEqual(applied["status"], "applied")
            self.assertEqual(
                migrated["migration"]["from_patch"],
                {
                    "path": str(helper.LEGACY_PATCH_RELATIVE),
                    "sha256": helper.LEGACY_PATCH_SHA256,
                    "reverse_fuzz": 0,
                },
            )
            for relative, expected in helper.SOURCE_FILES.items():
                path = project / relative
                if expected["after"] is None:
                    self.assertFalse(path.exists(), relative)
                else:
                    self.assertEqual(
                        hashlib.sha256(path.read_bytes()).hexdigest(),
                        expected["after"],
                        str(relative),
                    )

    def test_actual_v12_postimage_migrates_to_current_postimage(self) -> None:
        """Replay the frozen V12 postimage backwards with zero fuzz.

        Set ``MEOMEO_SYSTEMUI_V12_FIXTURE`` to a full V12 ``frameworks/base``
        source fixture.  A fixture assembled from the pinned official r4
        sources and the frozen V12 patch is suitable.  The fixture is copied
        into a disposable Git
        checkout so all eleven source hashes and the real V12 patch context
        are exercised.  The test skips when the large source fixture is not
        present in the local checkout.
        """
        helper = load_helper()
        fixture_value = os.environ.get("MEOMEO_SYSTEMUI_V12_FIXTURE")
        if not fixture_value:
            self.skipTest(
                "set MEOMEO_SYSTEMUI_V12_FIXTURE for the V12 source integration fixture"
            )
        historical_root = Path(fixture_value).expanduser()
        if historical_root.name != "base" and (historical_root / "frameworks/base").is_dir():
            historical_root = historical_root / "frameworks/base"
        if not historical_root.is_dir():
            self.skipTest(f"the V12 source fixture is unavailable: {historical_root}")
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-v12-migration-") as raw:
            root = Path(raw)
            files: dict[str, bytes] = {}
            for relative, expected in helper.LEGACY_CONTINUOUS_POSTIMAGE_V12_SOURCE_SHA256.items():
                source = historical_root / relative
                self.assertTrue(source.is_file(), f"missing V12 source fixture: {source}")
                data = source.read_bytes()
                self.assertEqual(
                    hashlib.sha256(data).hexdigest(),
                    expected,
                    f"unexpected V12 source hash: {relative}",
                )
                files[relative.as_posix()] = data
            project, revision = init_project(root, files)
            current_patch = root / "current.patch"
            current_patch.write_bytes(PATCH.read_bytes())
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_hash = helper.PATCH_SHA256
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
            try:
                migrated = helper.restore_composed_preimage(
                    root,
                    report=root / "restore.json",
                    dry_run=False,
                    supplied_patch_path=current_patch,
                )
                applied = helper.patch_tree(
                    root,
                    report=root / "current.json",
                    dry_run=False,
                    supplied_patch_path=current_patch,
                )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
            self.assertEqual(migrated["status"], "migrated")
            self.assertEqual(
                migrated["restore"]["source_state"],
                helper.LEGACY_CONTINUOUS_POSTIMAGE_V12_STATE,
            )
            self.assertEqual(applied["status"], "applied")
            self.assertEqual(
                migrated["migration"]["from_state"],
                helper.LEGACY_CONTINUOUS_POSTIMAGE_V12_STATE,
            )
            self.assertEqual(
                migrated["migration"]["from_patch"],
                {
                    "path": str(helper.V12_LEGACY_PATCH_RELATIVE),
                    "sha256": helper.V12_LEGACY_PATCH_SHA256,
                    "reverse_fuzz": 0,
                },
            )
            for relative, expected in helper.SOURCE_FILES.items():
                path = project / relative
                if expected["after"] is None:
                    self.assertFalse(path.exists(), relative)
                else:
                    self.assertEqual(
                        hashlib.sha256(path.read_bytes()).hexdigest(),
                        expected["after"],
                        str(relative),
                    )

    def test_named_legacy_preimage_rejects_partial_mix_without_mutation(self) -> None:
        helper = load_helper()
        base = {
            "packages/SystemUI/CornerOne.java": b"composed-preimage-one\n",
            "packages/SystemUI/CornerTwo.java": b"composed-preimage-two\n",
        }
        legacy = {
            "packages/SystemUI/CornerOne.java": b"legacy-volume-one\n",
            "packages/SystemUI/CornerTwo.java": b"legacy-notification-two\n",
        }
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-legacy-mix-") as raw:
            root = Path(raw)
            project, revision = init_project(root, base)
            (project / "packages/SystemUI/CornerOne.java").write_bytes(legacy["packages/SystemUI/CornerOne.java"])
            (project / "packages/SystemUI/CornerTwo.java").write_bytes(b"unreviewed-mix\n")
            patch = root / "continuous.patch"
            patch.write_bytes(synthetic_patch())
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_hash = helper.PATCH_SHA256
            original_files = helper.SOURCE_FILES
            original_upstream = helper.UPSTREAM_BASE_SOURCE_SHA256
            original_legacy = helper.LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
            helper.SOURCE_FILES = {
                Path(relative): {
                    "before": hashlib.sha256(base[relative]).hexdigest(),
                    "after": hashlib.sha256(base[relative] + b"after").hexdigest(),
                }
                for relative in base
            }
            helper.UPSTREAM_BASE_SOURCE_SHA256 = {
                Path(relative): hashlib.sha256(base[relative]).hexdigest()
                for relative in base
            }
            helper.LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256 = {
                Path(relative): hashlib.sha256(legacy[relative]).hexdigest()
                for relative in legacy
            }
            before = {
                relative: (project / relative).read_bytes()
                for relative in base
            }
            try:
                with self.assertRaises(helper.PatchError):
                    helper.restore_composed_preimage(
                        root,
                        report=root / "restore-receipt.json",
                        dry_run=False,
                        supplied_patch_path=patch,
                    )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
                helper.SOURCE_FILES = original_files
                helper.UPSTREAM_BASE_SOURCE_SHA256 = original_upstream
                helper.LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256 = original_legacy
            self.assertEqual(
                {
                    relative: (project / relative).read_bytes()
                    for relative in base
                },
                before,
            )
            self.assertFalse((root / "restore-receipt.json").exists())


if __name__ == "__main__":
    unittest.main()
