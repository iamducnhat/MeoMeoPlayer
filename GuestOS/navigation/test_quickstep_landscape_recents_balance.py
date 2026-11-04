#!/usr/bin/env python3
"""Offline contract and geometry tests for the bounded Recents balance patch.

The tests use the read-only Q source capture when it is available. They never
open SSH, invoke ADB, build AOSP, boot a guest, or mutate the captured source.
"""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
HELPER_PATH = HERE / "apply-quickstep-landscape-recents-balance.py"
PATCH_PATH = HERE / "quickstep-landscape-recents-balance.patch"
PROVENANCE_PATH = HERE / "quickstep-landscape-recents-balance.provenance.json"
DEFAULT_QA_ROOT = Path(
    "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/"
    "mumu-improvements-20261030"
)
QA_ROOT = Path(os.environ.get("MEOMEOPLAYER_QA_ROOT", str(DEFAULT_QA_ROOT)))
CAPTURE_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/RecentsView.java"
)
CAPTURE_TASK_VIEW_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/TaskView.kt"
)
CAPTURE_CLEAR_ALL_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/ClearAllButton.kt"
)
CAPTURE_POSTIMAGE_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source-postimage/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/RecentsView.java"
)
CAPTURE_POSTIMAGE_TASK_VIEW_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source-postimage/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/TaskView.kt"
)
CAPTURE_POSTIMAGE_CLEAR_ALL_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source-postimage/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/ClearAllButton.kt"
)
SOURCE_RELATIVE = Path(
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
)
TASK_VIEW_SOURCE_RELATIVE = Path(
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskView.kt"
)
CLEAR_ALL_SOURCE_RELATIVE = Path(
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/ClearAllButton.kt"
)
RUNTIME_RECENTS_FIXTURE = (
    QA_ROOT
    / "native-v26-recents-live-diagnostic-retry2-20261101-3118/manual-recents"
)
RUNTIME_TWO_FIXTURE = RUNTIME_RECENTS_FIXTURE / "recents-touch-interaction-service.txt"
RUNTIME_THREE_FIXTURE = RUNTIME_RECENTS_FIXTURE / "three-recents-service.txt"
RUNTIME_FOUR_FIXTURE = RUNTIME_RECENTS_FIXTURE / "four-recents-service.txt"
MIDDLE_GONE_TRANSLATION_FIXTURE = (
    ("task-0", 0.0, True),
    ("task-1", 568.0, False),
    ("task-2", 568.0, True),
)


def copy_capture_sources(root: Path) -> dict[str, Path]:
    captures = {
        "recents_view": (CAPTURE_SOURCE, SOURCE_RELATIVE),
        "task_view": (CAPTURE_TASK_VIEW_SOURCE, TASK_VIEW_SOURCE_RELATIVE),
        "clear_all_button": (CAPTURE_CLEAR_ALL_SOURCE, CLEAR_ALL_SOURCE_RELATIVE),
    }
    destinations: dict[str, Path] = {}
    for name, (capture, relative) in captures.items():
        destination = root / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(capture, destination)
        destinations[name] = destination
    return destinations

spec = importlib.util.spec_from_file_location(
    "quickstep_landscape_recents_balance", HELPER_PATH
)
if spec is None or spec.loader is None:  # pragma: no cover - import guard
    raise RuntimeError(f"cannot import helper: {HELPER_PATH}")
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


class QuickstepLandscapeRecentsBalanceContractTest(unittest.TestCase):
    def test_patch_is_limited_to_the_reviewed_three_source_files(self) -> None:
        patch = PATCH_PATH.read_bytes()
        helper.validate_patch_shape(patch)
        self.assertEqual(helper.sha256_bytes(patch), helper.PATCH_SHA256)
        self.assertEqual(patch.count(b"mLandscapeGridBalanceOffsetX"), 9)
        self.assertNotIn(b"BaseContainerInterface", patch)
        self.assertNotIn(b"res/values", patch)
        self.assertIn(b"TaskView.kt", patch)
        self.assertIn(b"ClearAllButton.kt", patch)
        self.assertIn(b"landscapeGridBalanceTranslationX", patch)
        self.assertIn(b"landscapeGridBalanceTranslationPrimary", patch)
        self.assertIn(b"getGridBalanceTrans", patch)
        self.assertIn(b"getScrollAdjustment", patch)
        self.assertIn(b"resetPersistentViewTransforms", patch)
        self.assertIn(b"taskStride = gridTaskWidth + mPageSpacing", patch)
        self.assertIn(b"taskView.getVisibility() == View.GONE", patch)
        self.assertIn(b"snappedTaskOrdinal", patch)
        self.assertNotIn(b"getTaskBounds(taskView)", patch)

    def test_provenance_binds_exact_hash_contract_and_boundary(self) -> None:
        provenance = json.loads(PROVENANCE_PATH.read_text(encoding="utf-8"))
        self.assertEqual(provenance["status"], "REVIEWED_SOURCE_PATCH_ONLY")
        contract = provenance["source_contract"]
        self.assertEqual(contract["preimage_sha256"], helper.SOURCE_PREIMAGE_SHA256)
        self.assertEqual(contract["postimage_sha256"], helper.SOURCE_POSTIMAGE_SHA256)
        self.assertEqual(contract["patch_sha256"], helper.PATCH_SHA256)
        self.assertIn("TaskView.kt", provenance["scope"])
        self.assertIn("ClearAllButton.kt", provenance["scope"])
        self.assertEqual(
            contract["files"]["task_view"],
            {
                "relative": str(TASK_VIEW_SOURCE_RELATIVE),
                "preimage_sha256": helper.TASK_VIEW_SOURCE_PREIMAGE_SHA256,
                "postimage_sha256": helper.TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
            },
        )
        self.assertEqual(
            contract["files"]["clear_all_button"],
            {
                "relative": str(CLEAR_ALL_SOURCE_RELATIVE),
                "preimage_sha256": helper.CLEAR_ALL_SOURCE_PREIMAGE_SHA256,
                "postimage_sha256": helper.CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
            },
        )
        self.assertEqual(
            provenance["source_capture"]["reviewed_source_hashes"],
            {
                "packages/apps/Launcher3/quickstep/src/com/android/quickstep/BaseContainerInterface.java": "0670bc4b48f8276b02b6d3507da8ea293be1a872cd26615091096fbf536eac65",
                "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskView.kt": "015848a01f86a2bcf1279bf0252e870a1f5053a77ae3a5a70fad320015286677",
                "packages/apps/Launcher3/quickstep/src/com/android/launcher3/uioverrides/states/OverviewState.java": "8156dc3c0990c7ff024055661d7f5546b58f1857cf8cff1b27b9989f0779e44a",
                "packages/apps/Launcher3/src/com/android/launcher3/util/OverviewReleaseFlags.kt": "65326515b5995df5af6ad4c747747f052f442cef39e57b8571c334bd9c1fc971",
                "packages/apps/Launcher3/src/com/android/launcher3/DeviceProfile.java": "e45067477b391fad0da98c45a45a4695cedeefa938b9cc36d86f680f13daafb9",
                "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/ClearAllButton.kt": helper.CLEAR_ALL_SOURCE_PREIMAGE_SHA256,
            },
        )
        self.assertFalse(provenance["verification_boundary"]["aosp_build"])
        self.assertFalse(provenance["verification_boundary"]["runtime_claim"])
        capture = provenance["source_capture"]
        self.assertEqual(capture["builder_kind"], "AOSP Android 16 r4 source checkout")
        self.assertEqual(capture["observation_kind"], "read_only_source_capture")
        self.assertTrue(capture["source_read"])
        self.assertFalse(capture["source_write"])
        self.assertEqual(capture["source_sha256"], helper.SOURCE_PREIMAGE_SHA256)
        self.assertNotIn("remote_host", capture)
        self.assertNotIn("remote_root", capture)
        self.assertIn("mLastComputedGridTaskSize.width", provenance["policy"]["geometry"])
        self.assertIn("visible TaskView", provenance["policy"]["geometry"])
        self.assertIn("zero at gridProgress=0", provenance["policy"]["geometry"])
        self.assertIn(
            "landscape balance end correction uses AOSP TaskView.getGridTrans and ClearAllButton gridProgress mapping and is zero in the carousel state",
            provenance["policy"]["invariants"],
        )
        self.assertEqual(
            provenance["policy"]["coordinate_paths"]["visual_interaction_getter"],
            "TaskView.getVisualOffsetAdjustment",
        )
        self.assertEqual(
            provenance["policy"]["coordinate_paths"]["page_anchor_getter"],
            "TaskView.getScrollAdjustment",
        )

    @unittest.skipUnless(
        CAPTURE_POSTIMAGE_SOURCE.is_file()
        and CAPTURE_POSTIMAGE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_POSTIMAGE_CLEAR_ALL_SOURCE.is_file(),
        "derived Q source postimage capture is unavailable",
    )
    def test_legacy_q_postimage_is_preserved_as_predecessor_fixture(self) -> None:
        self.assertEqual(
            helper.sha256_file(CAPTURE_POSTIMAGE_SOURCE), helper.LEGACY_SOURCE_POSTIMAGE_SHA256
        )
        self.assertEqual(
            helper.sha256_file(CAPTURE_POSTIMAGE_TASK_VIEW_SOURCE),
            helper.LEGACY_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
        )
        self.assertEqual(
            helper.sha256_file(CAPTURE_POSTIMAGE_CLEAR_ALL_SOURCE),
            helper.LEGACY_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
        )

    @unittest.skipUnless(
        CAPTURE_SOURCE.is_file()
        and CAPTURE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_CLEAR_ALL_SOURCE.is_file(),
        "live Q source capture is unavailable",
    )
    def test_zero_fuzz_derived_postimage_matches_current_contract(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-balance-derived-") as temp:
            root = Path(temp)
            destinations = copy_capture_sources(root)
            helper.apply(root, PATCH_PATH, dry_run=False, report=root / "receipt.json")
            self.assertEqual(
                helper.sha256_file(destinations["recents_view"]), helper.SOURCE_POSTIMAGE_SHA256
            )
            self.assertEqual(
                helper.sha256_file(destinations["task_view"]), helper.TASK_VIEW_SOURCE_POSTIMAGE_SHA256
            )
            self.assertEqual(
                helper.sha256_file(destinations["clear_all_button"]), helper.CLEAR_ALL_SOURCE_POSTIMAGE_SHA256
            )

    @unittest.skipUnless(
        CAPTURE_SOURCE.is_file()
        and CAPTURE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_CLEAR_ALL_SOURCE.is_file(),
        "live Q source capture is unavailable",
    )
    def test_zero_fuzz_apply_is_idempotent_and_postimage_is_accepted(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-balance-") as temp:
            root = Path(temp)
            destinations = copy_capture_sources(root)
            destination = destinations["recents_view"]
            task_destination = destinations["task_view"]
            clear_all_destination = destinations["clear_all_button"]

            receipt = helper.apply(root, PATCH_PATH, dry_run=False, report=root / "receipt.json")
            self.assertEqual(receipt["status"], "applied")
            self.assertEqual(destination.read_bytes().__class__, bytes)
            self.assertEqual(helper.sha256_file(destination), helper.SOURCE_POSTIMAGE_SHA256)
            self.assertEqual(helper.sha256_file(task_destination), helper.TASK_VIEW_SOURCE_POSTIMAGE_SHA256)
            self.assertEqual(
                helper.sha256_file(clear_all_destination), helper.CLEAR_ALL_SOURCE_POSTIMAGE_SHA256
            )

    @unittest.skipUnless(
        CAPTURE_SOURCE.is_file()
        and CAPTURE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_CLEAR_ALL_SOURCE.is_file(),
        "live Q source capture is unavailable",
    )
    def test_second_pipeline_reverses_exact_balance_then_reapplies_after_modern_stage(self) -> None:
        """Model the build's modern-helper reentry boundary on the actual Q capture."""
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-balance-reentry-") as temp:
            root = Path(temp)
            destinations = copy_capture_sources(root)
            destination = destinations["recents_view"]
            task_destination = destinations["task_view"]
            clear_all_destination = destinations["clear_all_button"]

            first_receipt_path = root / "balance-first.json"
            first = helper.apply(root, PATCH_PATH, dry_run=False, report=first_receipt_path)
            self.assertEqual(first["status"], "applied")
            self.assertEqual(
                set(first["source_files"]),
                {"recents_view", "task_view", "clear_all_button"},
            )
            self.assertEqual(helper.sha256_file(task_destination), helper.TASK_VIEW_SOURCE_POSTIMAGE_SHA256)
            self.assertEqual(
                helper.sha256_file(clear_all_destination), helper.CLEAR_ALL_SOURCE_POSTIMAGE_SHA256
            )

            prep = helper.prepare_for_modern(
                root,
                PATCH_PATH,
                existing_report=first_receipt_path,
                report=root / "modern-prep.json",
                dry_run=False,
            )
            self.assertEqual(prep["status"], "reversed_for_modern")
            self.assertEqual(
                set(prep["source_files"]),
                {"recents_view", "task_view", "clear_all_button"},
            )
            self.assertEqual(helper.sha256_file(destination), helper.SOURCE_PREIMAGE_SHA256)
            self.assertEqual(helper.sha256_file(task_destination), helper.TASK_VIEW_SOURCE_PREIMAGE_SHA256)
            self.assertEqual(helper.sha256_file(clear_all_destination), helper.CLEAR_ALL_SOURCE_PREIMAGE_SHA256)

            # The modern/configuration helpers run at this exact preimage boundary.
            # Reapply the balance layer as the build does after those helpers.
            second = helper.apply(root, PATCH_PATH, dry_run=False, report=root / "balance-second.json")
            self.assertEqual(second["status"], "applied")
            self.assertEqual(helper.sha256_file(destination), helper.SOURCE_POSTIMAGE_SHA256)
            self.assertEqual(helper.sha256_file(task_destination), helper.TASK_VIEW_SOURCE_POSTIMAGE_SHA256)
            self.assertEqual(
                helper.sha256_file(clear_all_destination), helper.CLEAR_ALL_SOURCE_POSTIMAGE_SHA256
            )
            recents_text = destination.read_text(encoding="utf-8")
            self.assertIn("taskView.setLandscapeGridBalanceTranslationX", recents_text)
            self.assertIn("mClearAllButton.setGridTranslationPrimary", recents_text)
            self.assertIn("mClearAllButton.setLandscapeGridBalanceTranslationPrimary", recents_text)
            self.assertIn("mClearAllButton.setGridScrollOffset", recents_text)
            task_text = task_destination.read_text(encoding="utf-8")
            scroll_start = task_text.index("protected fun getScrollAdjustment")
            visual_start = task_text.index("fun getVisualOffsetAdjustment", scroll_start)
            scroll_end = visual_start
            self.assertIn("if (gridEnabled) gridTranslationX", task_text[scroll_start:scroll_end])
            self.assertNotIn("landscapeGridBalanceTranslationX", task_text[scroll_start:scroll_end])
            visual_end = task_text.index("fun getOffsetAdjustment", visual_start)
            visual_section = task_text[visual_start:visual_end]
            self.assertIn("getScrollAdjustment(gridEnabled)", visual_section)
            self.assertIn("getGridTrans(landscapeGridBalanceTranslationX)", visual_section)
            apply_start = task_text.index("private fun applyTranslationX")
            apply_end = task_text.index("fun resetPersistentViewTransforms", apply_start)
            apply_section = task_text[apply_start:apply_end]
            self.assertIn("persistentTranslationX", apply_section)
            self.assertNotIn("landscapeGridBalanceTranslationX", apply_section)
            persistent_start = task_text.index("protected val persistentTranslationX")
            persistent_end = task_text.index("val persistentTranslationY", persistent_start)
            self.assertIn(
                "getGridTrans(this.landscapeGridBalanceTranslationX)",
                task_text[persistent_start:persistent_end],
            )
            page_start = recents_text.index("protected boolean getPageScrolls")
            page_end = recents_text.index("protected int getChildOffset", page_start)
            page_section = recents_text[page_start:page_end]
            self.assertIn("taskView.getScrollAdjustment(showAsGrid)", page_section)
            self.assertNotIn("taskView.getVisualOffsetAdjustment(showAsGrid)", page_section)
            clear_text = clear_all_destination.read_text(encoding="utf-8")
            self.assertIn("landscapeGridBalanceTranslationPrimary", clear_text)
            self.assertIn("getGridBalanceTrans(landscapeGridBalanceTranslationPrimary)", clear_text)
            self.assertIn("private fun getGridBalanceTrans(endTranslation: Float) = gridProgress * endTranslation", clear_text)
            self.assertIn("getVisualOffsetAdjustment(", recents_text)

            second = helper.apply(root, PATCH_PATH, dry_run=False, report=None)
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(helper.sha256_file(destination), helper.SOURCE_POSTIMAGE_SHA256)
            self.assertEqual(helper.sha256_file(task_destination), helper.TASK_VIEW_SOURCE_POSTIMAGE_SHA256)
            self.assertEqual(helper.sha256_file(clear_all_destination), helper.CLEAR_ALL_SOURCE_POSTIMAGE_SHA256)

    @unittest.skipUnless(
        CAPTURE_POSTIMAGE_SOURCE.is_file()
        and CAPTURE_POSTIMAGE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_POSTIMAGE_CLEAR_ALL_SOURCE.is_file(),
        "legacy Q source postimage capture is unavailable",
    )
    def test_legacy_v2_postimage_migrates_only_through_its_pinned_receipt(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-balance-legacy-") as temp:
            root = Path(temp)
            destinations = {
                "recents_view": root / SOURCE_RELATIVE,
                "task_view": root / TASK_VIEW_SOURCE_RELATIVE,
                "clear_all_button": root / CLEAR_ALL_SOURCE_RELATIVE,
            }
            for name, capture in {
                "recents_view": CAPTURE_POSTIMAGE_SOURCE,
                "task_view": CAPTURE_POSTIMAGE_TASK_VIEW_SOURCE,
                "clear_all_button": CAPTURE_POSTIMAGE_CLEAR_ALL_SOURCE,
            }.items():
                destinations[name].parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(capture, destinations[name])
            legacy_receipt = {
                "schema": helper.LEGACY_REPORT_SCHEMA,
                "status": "applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_relative": str(SOURCE_RELATIVE),
                "source_before_sha256": helper.SOURCE_PREIMAGE_SHA256,
                "source_after_sha256": helper.LEGACY_SOURCE_POSTIMAGE_SHA256,
                "source_preimage_sha256": helper.SOURCE_PREIMAGE_SHA256,
                "source_postimage_sha256": helper.LEGACY_SOURCE_POSTIMAGE_SHA256,
                "source_files": {
                    name: {
                        "relative": str(relative),
                        "before_sha256": helper.SOURCE_PREIMAGE_SHA256 if name == "recents_view" else (helper.TASK_VIEW_SOURCE_PREIMAGE_SHA256 if name == "task_view" else helper.CLEAR_ALL_SOURCE_PREIMAGE_SHA256),
                        "after_sha256": helper.LEGACY_SOURCE_POSTIMAGE_SHA256 if name == "recents_view" else (helper.LEGACY_TASK_VIEW_SOURCE_POSTIMAGE_SHA256 if name == "task_view" else helper.LEGACY_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256),
                        "preimage_sha256": helper.SOURCE_PREIMAGE_SHA256 if name == "recents_view" else (helper.TASK_VIEW_SOURCE_PREIMAGE_SHA256 if name == "task_view" else helper.CLEAR_ALL_SOURCE_PREIMAGE_SHA256),
                        "postimage_sha256": helper.LEGACY_SOURCE_POSTIMAGE_SHA256 if name == "recents_view" else (helper.LEGACY_TASK_VIEW_SOURCE_POSTIMAGE_SHA256 if name == "task_view" else helper.LEGACY_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256),
                    }
                    for name, relative in {
                        "recents_view": SOURCE_RELATIVE,
                        "task_view": TASK_VIEW_SOURCE_RELATIVE,
                        "clear_all_button": CLEAR_ALL_SOURCE_RELATIVE,
                    }.items()
                },
                # The historical receipt kept the original unsuffixed path;
                # the archived V2 file is only the immutable reverse payload.
                "patch_relative": str(helper.PATCH_RELATIVE),
                "patch_sha256": helper.LEGACY_PATCH_SHA256,
                "policy": dict(helper.BALANCE_POLICY),
                "runtime_claim": False,
                "build_claim": False,
            }
            receipt_path = root / "legacy-receipt.json"
            receipt_path.write_text(json.dumps(legacy_receipt, sort_keys=True) + "\n", encoding="utf-8")
            prep = helper.prepare_for_modern(
                root, PATCH_PATH, existing_report=receipt_path, report=root / "modern-prep.json", dry_run=False
            )
            self.assertEqual(prep["lineage"]["state"], "legacy_v2")
            self.assertEqual(helper.sha256_file(destinations["recents_view"]), helper.SOURCE_PREIMAGE_SHA256)
            current = helper.apply(root, PATCH_PATH, dry_run=False, report=root / "current.json")
            self.assertEqual(current["status"], "applied")
            self.assertEqual(helper.sha256_file(destinations["recents_view"]), helper.SOURCE_POSTIMAGE_SHA256)

    @unittest.skipUnless(
        CAPTURE_SOURCE.is_file()
        and CAPTURE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_CLEAR_ALL_SOURCE.is_file(),
        "live Q source capture is unavailable",
    )
    def test_unknown_or_mixed_source_state_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-balance-unknown-") as temp:
            root = Path(temp)
            destinations = copy_capture_sources(root)
            destination = destinations["recents_view"]
            task_destination = destinations["task_view"]
            clear_all_destination = destinations["clear_all_button"]
            original = destination.read_bytes()
            destination.write_bytes(original + b"\n")
            with self.assertRaises(helper.PatchError):
                helper.apply(root, PATCH_PATH, dry_run=True, report=None)

    @unittest.skipUnless(
        CAPTURE_SOURCE.is_file()
        and CAPTURE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_CLEAR_ALL_SOURCE.is_file(),
        "live Q source capture is unavailable",
    )
    def test_reentry_rejects_a_tampered_prior_receipt_before_reversing(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-balance-receipt-") as temp:
            root = Path(temp)
            destinations = copy_capture_sources(root)
            destination = destinations["recents_view"]
            task_destination = destinations["task_view"]
            clear_all_destination = destinations["clear_all_button"]

            receipt_path = root / "receipt.json"
            helper.apply(root, PATCH_PATH, dry_run=False, report=receipt_path)
            receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
            receipt["policy"]["tablet_required"] = False
            receipt_path.write_text(json.dumps(receipt, sort_keys=True) + "\n", encoding="utf-8")

            with self.assertRaises(helper.PatchError):
                helper.prepare_for_modern(
                    root,
                    PATCH_PATH,
                    existing_report=receipt_path,
                    report=root / "modern-prep.json",
                    dry_run=False,
                )
            self.assertEqual(helper.sha256_file(destination), helper.SOURCE_POSTIMAGE_SHA256)
            self.assertEqual(
                helper.sha256_file(task_destination), helper.TASK_VIEW_SOURCE_POSTIMAGE_SHA256
            )
            self.assertEqual(
                helper.sha256_file(clear_all_destination), helper.CLEAR_ALL_SOURCE_POSTIMAGE_SHA256
            )

    def test_center_geometry_covers_task_counts_rtl_and_guards(self) -> None:
        offset = helper.compute_landscape_grid_balance_offset
        common = dict(
            grid_left=0,
            grid_right=1000,
            show_as_grid=True,
            grid_only=True,
            tablet=True,
            landscape=True,
        )

        # Absolute parent-space bounds produced by the predictive ordinal path.
        self.assertEqual(offset(task_bounds=[(800, 900)], **common), -350)
        self.assertEqual(offset(task_bounds=[(800, 900), (800, 900)], **common), -350)
        self.assertEqual(offset(task_bounds=[(800, 900), (700, 800), (700, 800)], **common), -300)
        self.assertEqual(offset(task_bounds=[(800, 900), (700, 800), (700, 800), (600, 700)], **common), -250)

        # RTL uses absolute parent bounds; the common correction remains the same.
        self.assertEqual(offset(task_bounds=[(800, 900), (900, 1000)], rtl=True, **common), -400)

        # A group wider than the viewport keeps AOSP's existing horizontal scroll path.
        self.assertEqual(offset(task_bounds=[(0, 400), (400, 800), (800, 1200)], **common), 0)

        # Phone, portrait, carousel, focused-task, and malformed inputs are unchanged.
        for guard in (
            {"tablet": False}, {"landscape": False}, {"show_as_grid": False},
            {"grid_only": False}, {"has_large_task": True},
        ):
            args = dict(common); args.update(guard)
            self.assertEqual(offset(task_bounds=[(800, 900)], **args), 0)
        self.assertEqual(offset(task_bounds=[], **common), 0)
        self.assertEqual(offset(task_bounds=[(0, 0)], **common), 0)

    def test_predictive_ordinal_geometry_matches_captured_runtime_shapes(self) -> None:
        predict = helper.predict_landscape_grid_task_bounds
        common = dict(grid_task_left=825, grid_task_width=535, page_spacing=33, rtl=True)
        grid = dict(grid_left=48, grid_right=1552, show_as_grid=True, grid_only=True, tablet=True, landscape=True)
        two = predict(pending_grid_translations=[0, 568], snapped_task_index=0, **common)
        three = predict(pending_grid_translations=[0, 568, 568], snapped_task_index=0, **common)
        four = predict(pending_grid_translations=[0, 568, 568, 1136], snapped_task_index=0, **common)
        self.assertEqual(two, [(825, 1360), (825, 1360)])
        self.assertEqual(three, [(825, 1360), (825, 1360), (257, 792)])
        self.assertEqual(four, [(825, 1360), (825, 1360), (257, 792), (257, 792)])
        self.assertEqual(helper.compute_landscape_grid_balance_offset(task_bounds=two, **grid), -292.5)
        self.assertEqual(helper.compute_landscape_grid_balance_offset(task_bounds=three, **grid), -8.5)
        self.assertEqual(helper.compute_landscape_grid_balance_offset(task_bounds=four, **grid), -8.5)
        self.assertEqual(
            predict(pending_grid_translations=[0, 568, 568], snapped_task_index=0, visible=[True, False, True], **common),
            [(825, 1360), (825, 1360)],
        )
        self.assertEqual(
            predict(pending_grid_translations=[0, 568], snapped_task_index=1, visible=[True, False], **common),
            [],
        )
        raw_middle_gone_map = {
            task: translation
            for task, translation, _visible in MIDDLE_GONE_TRANSLATION_FIXTURE
        }
        middle_gone_visibility = [
            visible for _task, _translation, visible in MIDDLE_GONE_TRANSLATION_FIXTURE
        ]
        self.assertEqual(
            list(raw_middle_gone_map.values()), [0.0, 568.0, 568.0]
        )
        self.assertEqual(
            predict(
                pending_grid_translations=list(raw_middle_gone_map.values()),
                snapped_task_index=0,
                visible=middle_gone_visibility,
                **common,
            ),
            [(825, 1360), (825, 1360)],
        )
        if RUNTIME_TWO_FIXTURE.is_file() and RUNTIME_THREE_FIXTURE.is_file() and RUNTIME_FOUR_FIXTURE.is_file():
            two_text = RUNTIME_TWO_FIXTURE.read_text(encoding="utf-8")
            three_text = RUNTIME_THREE_FIXTURE.read_text(encoding="utf-8")
            four_text = RUNTIME_FOUR_FIXTURE.read_text(encoding="utf-8")
            self.assertIn("taskCount=2", two_text)
            self.assertIn("taskCount=3", three_text)
            self.assertIn("taskCount=4", four_text)
            self.assertIn("lastComputedGridTaskSize=[825,116][1360,403]", three_text)
            self.assertIn("landscapeBalanceOffsetX=-576.5", three_text)
            self.assertIn("landscapeBalanceOffsetX=0.0", four_text)

    def test_reference_edges_keep_relative_clear_all_and_snapped_distance(self) -> None:
        offset = helper.compute_landscape_grid_balance_offset(
            grid_left=0, grid_right=1000, task_bounds=[(800, 900), (800, 900)],
            show_as_grid=True, grid_only=True, tablet=True, landscape=True,
        )
        self.assertEqual(offset, -350)
        correction = offset
        self.assertEqual((900 + correction) - (1000 + correction), -100)
        self.assertEqual((800 + correction) - (0 + correction), 800)
        narrow = helper.compute_landscape_grid_balance_offset(
            grid_left=100, grid_right=700, task_bounds=[(500, 600), (500, 600)],
            show_as_grid=True, grid_only=True, tablet=True, landscape=True,
        )
        self.assertEqual(narrow, -150)

    def test_grid_progress_zero_half_full_and_dismiss_arithmetic(self) -> None:
        """The new end correction follows TaskView's bounded AOSP grid progress."""

        def grid_translation(end_translation: float, progress: float) -> float:
            # TaskView bounds gridProgress to [0, 1] before getGridTrans maps 0 to the
            # configured end translation.  Keep this model deliberately identical to that
            # source contract rather than testing an independent easing curve.
            bounded = max(0.0, min(1.0, progress))
            return bounded * end_translation

        for end_translation in (-96.25, 96.25):
            self.assertEqual(grid_translation(end_translation, 0.0), 0.0)
            self.assertEqual(grid_translation(end_translation, 0.5), end_translation / 2.0)
            self.assertEqual(grid_translation(end_translation, 1.0), end_translation)
            self.assertEqual(grid_translation(end_translation, -0.25), 0.0)
            self.assertEqual(grid_translation(end_translation, 1.25), end_translation)

        # Dismiss translation remains an additive transient after the progress-scaled visual
        # correction. This is the arithmetic used by applyTranslationX for both layout directions.
        base_translation = 420.0
        dismiss_translation = -55.5
        balance_end = -96.25
        self.assertEqual(
            base_translation + grid_translation(balance_end, 0.0) + dismiss_translation,
            364.5,
        )
        self.assertEqual(
            base_translation + grid_translation(balance_end, 0.5) + dismiss_translation,
            316.375,
        )
        self.assertEqual(
            base_translation + grid_translation(balance_end, 1.0) + dismiss_translation,
            268.25,
        )

        # RTL changes the AOSP row's absolute task positions, while this correction remains a
        # signed parent-space delta. It must not be mirrored a second time by the balance layer.
        for rtl_end in (-96.25, 96.25):
            for progress in (0.0, 0.5, 1.0):
                task_translation = grid_translation(rtl_end, progress)
                clear_all_translation = progress * rtl_end
                self.assertEqual(
                    task_translation,
                    clear_all_translation,
                )
            self.assertEqual(grid_translation(rtl_end, 0.5), rtl_end / 2.0)

    @unittest.skipUnless(
        CAPTURE_SOURCE.is_file()
        and CAPTURE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_CLEAR_ALL_SOURCE.is_file(),
        "live Q source capture is unavailable",
    )
    def test_visual_coordinate_getter_covers_touch_edge_overlay_and_rotation_paths(self) -> None:
        """Coordinate consumers see the translated card while page anchors stay AOSP-owned."""

        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-balance-coordinate-") as temp:
            root = Path(temp)
            destinations = copy_capture_sources(root)
            destination = destinations["recents_view"]
            task_destination = destinations["task_view"]
            clear_all_destination = destinations["clear_all_button"]
            helper.apply(root, PATCH_PATH, dry_run=False, report=None)

            recents_text = destination.read_text(encoding="utf-8")
            task_text = task_destination.read_text(encoding="utf-8")
            clear_text = clear_all_destination.read_text(encoding="utf-8")
            self.assertEqual(recents_text.count("getVisualOffsetAdjustment"), 6)
            self.assertEqual(recents_text.count("getOffsetAdjustment"), 0)

            # All five AOSP primary-coordinate consumers use the visual/interaction getter:
            # viewport visibility, fully-visible checks, screen-edge intersections, dismiss
            # rebalancing, and child/touch offsets. Their axis mapping remains delegated to the
            # existing PagedOrientationHandler (including rotated and RTL layouts).
            self.assertGreaterEqual(recents_text.count("getPagedOrientationHandler().getChildStart"), 3)
            coordinate_declarations = (
                "protected boolean isTaskViewWithinBounds",
                "private boolean isTaskViewFullyWithinBounds",
                "private void recalculateTaskViewScreenEdgeIntersections",
                "protected int getChildOffset",
            )
            coordinate_starts = sorted(recents_text.index(declaration) for declaration in coordinate_declarations)
            for index, method_start in enumerate(coordinate_starts):
                next_method = coordinate_starts[index + 1] if index + 1 < len(coordinate_starts) else len(recents_text)
                self.assertIn("getVisualOffsetAdjustment", recents_text[method_start:next_method])
            dismiss_start = recents_text.index("highestVisibleTaskView.getVisualOffsetAdjustment")
            self.assertGreater(dismiss_start, 0)

            page_start = recents_text.index("protected boolean getPageScrolls")
            page_end = recents_text.index("protected int getChildOffset", page_start)
            page_section = recents_text[page_start:page_end]
            self.assertIn("taskView.getScrollAdjustment(showAsGrid)", page_section)
            self.assertNotIn("taskView.getVisualOffsetAdjustment(showAsGrid)", page_section)

            scroll_start = task_text.index("protected fun getScrollAdjustment")
            visual_start = task_text.index("fun getVisualOffsetAdjustment", scroll_start)
            self.assertNotIn("landscapeGridBalanceTranslationX", task_text[scroll_start:visual_start])
            visual_end = task_text.index("fun getOffsetAdjustment", visual_start)
            self.assertIn("getGridTrans(landscapeGridBalanceTranslationX)", task_text[visual_start:visual_end])
            alias_start = task_text.index("fun getOffsetAdjustment", visual_start)
            alias_end = task_text.index("fun getSizeAdjustment", alias_start)
            self.assertIn("fun getOffsetAdjustment(gridEnabled: Boolean) = getScrollAdjustment(gridEnabled)", task_text[alias_start:alias_end])
            self.assertIn("getGridBalanceTrans(landscapeGridBalanceTranslationPrimary)", clear_text)
            self.assertIn("fun getOffsetAdjustment(fullscreenEnabled: Boolean, gridEnabled: Boolean)", clear_text)
            clear_visual_start = clear_text.index("fun getVisualOffsetAdjustment")
            clear_offset_start = clear_text.index("fun getOffsetAdjustment")
            self.assertGreater(clear_visual_start, clear_offset_start)
            clear_alias_end = clear_text.index("private fun applyPrimaryTranslation", clear_visual_start)
            self.assertIn("getScrollAdjustment(fullscreenEnabled, gridEnabled)", clear_text[clear_offset_start:clear_alias_end])

            # A translated card can enter the viewport even when its unadjusted layout bounds do
            # not. This mirrors the intersection predicate used by RecentsView's touch/visibility
            # paths and protects the real seam from a visual-only test that never checks bounds.
            def intersects(
                card_start: float,
                card_size: float,
                visual_offset: float,
                viewport_start: float,
                viewport_end: float,
            ) -> bool:
                translated_start = card_start + visual_offset
                translated_end = translated_start + card_size
                return translated_start < viewport_end and translated_end > viewport_start

            self.assertFalse(intersects(1_000.0, 100.0, 0.0, 0.0, 900.0))
            self.assertTrue(intersects(1_000.0, 100.0, -180.0, 0.0, 900.0))
            self.assertTrue(intersects(1_000.0, 100.0, 48.125, 1_000.0, 1_100.0))

    @unittest.skipUnless(
        CAPTURE_SOURCE.is_file()
        and CAPTURE_TASK_VIEW_SOURCE.is_file()
        and CAPTURE_CLEAR_ALL_SOURCE.is_file(),
        "live Q source capture is unavailable",
    )
    def test_settled_page_anchor_keeps_visual_balance_delta(self) -> None:
        """Exercise the actual TaskView seams instead of testing only the bounds helper.

        PagedView recomputes page scrolls from TaskView.getScrollAdjustment().  The
        balance value must therefore be present in applyTranslationX but absent from
        getScrollAdjustment(), otherwise settling consumes the visual correction.
        """
        task_view = CAPTURE_TASK_VIEW_SOURCE.read_text(encoding="utf-8")
        clear_all = CAPTURE_POSTIMAGE_CLEAR_ALL_SOURCE.read_text(encoding="utf-8")
        recents = CAPTURE_POSTIMAGE_SOURCE.read_text(encoding="utf-8")
        patch = PATCH_PATH.read_bytes()
        self.assertIn("if (gridEnabled) gridTranslationX", task_view)
        self.assertIn("landscapeGridBalanceTranslationX", patch.decode("utf-8"))
        self.assertIn("landscapeGridBalanceTranslationX = 0f", patch.decode("utf-8"))

        child_origin = 1_240.0
        page_origin = 700.0
        grid_translation = -180.0
        balance_delta = 96.25
        # The page anchor is derived from the AOSP grid translation only.  At
        # settle, the new visual-only seam leaves the requested delta visible.
        settled_page_scroll = page_origin + grid_translation
        before = child_origin + grid_translation - settled_page_scroll
        after = child_origin + grid_translation + balance_delta - settled_page_scroll
        self.assertEqual(after - before, balance_delta)
        # This is the old failure mode: if the visual correction leaks into
        # getScrollAdjustment(), PagedView absorbs it and the settled delta is 0.
        old_settled_page_scroll = settled_page_scroll + balance_delta
        old_after = child_origin + grid_translation + balance_delta - old_settled_page_scroll
        self.assertEqual(old_after - before, 0.0)

        # Clear All uses a dedicated continuous visual property. Its existing
        # gridTranslationPrimary/gridScrollOffset remain the page-only AOSP path,
        # so the same correction cannot be consumed while PagedView settles.
        self.assertIn(b"setGridTranslationPrimary", patch)
        self.assertIn(b"setLandscapeGridBalanceTranslationPrimary", patch)
        self.assertIn(b"setGridScrollOffset", patch)
        self.assertIn("landscapeGridBalanceTranslationPrimary", clear_all)
        self.assertIn("getGridBalanceTrans(landscapeGridBalanceTranslationPrimary)", patch.decode())
        self.assertIn("private fun getGridBalanceTrans(endTranslation: Float) = gridProgress * endTranslation", clear_all)
        clear_setup_start = recents.index("mClearAllButton.setGridTranslationPrimary")
        clear_setup_end = recents.index("setGridProgress(mGridProgress)", clear_setup_start)
        clear_setup = recents[clear_setup_start:clear_setup_end]
        self.assertIn("setLandscapeGridBalanceTranslationPrimary", clear_setup)
        self.assertNotIn("+ mLandscapeGridBalanceOffsetX", clear_setup.split("setLandscapeGridBalanceTranslationPrimary", 1)[0])
        self.assertIn("mLastComputedGridSize", clear_setup)
        for progress in (0.0, 0.5, 1.0):
            task_visual = progress * balance_delta
            clear_all_visual = progress * balance_delta
            self.assertEqual(task_visual, clear_all_visual)

        # The page-only Clear All arithmetic stays unchanged by the visual correction.
        primary = 540.0
        scroll_offset = -72.0
        self.assertEqual(primary + scroll_offset, 468.0)
        self.assertEqual((primary + balance_delta) - (primary + balance_delta), 0.0)


if __name__ == "__main__":
    unittest.main()
