#!/usr/bin/env python3
"""Focused offline tests for the on-demand Quickstep Recents dump diagnostics.

The tests use read-only Q source captures as exact fixtures. They never invoke
ADB, SSH, a guest build, a VM, or a runtime service.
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
HELPER_PATH = HERE / "apply-quickstep-landscape-recents-diagnostics.py"
PATCH_PATH = HERE / "quickstep-landscape-recents-diagnostics.patch"
PROVENANCE_PATH = HERE / "quickstep-landscape-recents-diagnostics.provenance.json"
DEFAULT_QA_ROOT = Path(
    "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/"
    "mumu-improvements-20261030"
)
QA_ROOT = Path(os.environ.get("MEOMEOPLAYER_QA_ROOT", str(DEFAULT_QA_ROOT)))
RECENTS_BASE_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/RecentsView.java"
)
RECENTS_LEGACY_BALANCE_POSTIMAGE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source-postimage/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/RecentsView.java"
)
TASK_VIEW_BASE_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/TaskView.kt"
)
CLEAR_ALL_BASE_SOURCE = (
    QA_ROOT
    / "recents-balance-live-source-20261031/source/packages/apps/Launcher3/"
    "quickstep/src/com/android/quickstep/views/ClearAllButton.kt"
)
TOUCH_SERVICE_PREIMAGE = (
    QA_ROOT
    / "v19-source-capture-actual-20261031/source/packages/apps/Launcher3/quickstep/"
    "src/com/android/quickstep/TouchInteractionService.java"
)
RECENTS_RELATIVE = Path(
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
)
TOUCH_SERVICE_RELATIVE = Path(
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/TouchInteractionService.java"
)


spec = importlib.util.spec_from_file_location("quickstep_landscape_recents_diagnostics", HELPER_PATH)
if spec is None or spec.loader is None:  # pragma: no cover - import guard
    raise RuntimeError(f"cannot import helper: {HELPER_PATH}")
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
BALANCE_HELPER_PATH = HERE / "apply-quickstep-landscape-recents-balance.py"
balance_spec = importlib.util.spec_from_file_location("quickstep_landscape_recents_balance_for_diagnostics", BALANCE_HELPER_PATH)
if balance_spec is None or balance_spec.loader is None:  # pragma: no cover
    raise RuntimeError(f"cannot import helper: {BALANCE_HELPER_PATH}")
balance_helper = importlib.util.module_from_spec(balance_spec)
balance_spec.loader.exec_module(balance_helper)
BALANCE_PATCH_PATH = HERE / "quickstep-landscape-recents-balance.patch"


def copy_source_fixture(root: Path) -> dict[str, Path]:
    destinations = {
        "recents_view": root / RECENTS_RELATIVE,
        "touch_interaction_service": root / TOUCH_SERVICE_RELATIVE,
    }
    task_destination = root / balance_helper.TASK_VIEW_SOURCE_RELATIVE
    clear_destination = root / balance_helper.CLEAR_ALL_SOURCE_RELATIVE
    for source, destination in (
        (RECENTS_BASE_SOURCE, destinations["recents_view"]),
        (TASK_VIEW_BASE_SOURCE, task_destination),
        (CLEAR_ALL_BASE_SOURCE, clear_destination),
        (TOUCH_SERVICE_PREIMAGE, destinations["touch_interaction_service"]),
    ):
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)
    balance_helper.apply(root, BALANCE_PATCH_PATH, dry_run=False, report=None)
    return destinations


class QuickstepLandscapeRecentsDiagnosticsContractTest(unittest.TestCase):
    @unittest.skipUnless(
        RECENTS_BASE_SOURCE.is_file() and TOUCH_SERVICE_PREIMAGE.is_file(),
        "Q diagnostic source fixtures are unavailable",
    )
    def test_exact_source_capture_hashes_are_the_reviewed_preimages(self) -> None:
        self.assertEqual(
            helper.sha256_file(RECENTS_BASE_SOURCE),
            "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07",
        )
        self.assertEqual(
            helper.sha256_file(RECENTS_LEGACY_BALANCE_POSTIMAGE),
            helper.LEGACY_SOURCE_CONTRACT["recents_view"]["preimage_sha256"],
        )
        self.assertEqual(
            helper.sha256_file(TOUCH_SERVICE_PREIMAGE),
            helper.SOURCE_CONTRACT["touch_interaction_service"]["preimage_sha256"],
        )
        with tempfile.TemporaryDirectory(prefix="quickstep-diagnostics-derived-preimage-") as temp:
            root = Path(temp)
            copy_source_fixture(root)
            self.assertEqual(
                helper.sha256_file(root / RECENTS_RELATIVE),
                helper.SOURCE_CONTRACT["recents_view"]["preimage_sha256"],
            )

    def test_patch_is_append_only_two_file_on_demand_diagnostic_contract(self) -> None:
        patch = PATCH_PATH.read_bytes()
        helper.validate_patch_shape(patch)
        self.assertEqual(helper.sha256_bytes(patch), helper.PATCH_SHA256)
        self.assertIn(b"dumpLandscapeGridBalance", patch)
        self.assertIn(b"getOverviewPanel()", patch)
        self.assertIn(b"showAsGrid=", patch)
        self.assertIn(b"gridProgress=", patch)
        self.assertIn(b"lastComputedGridSize=", patch)
        self.assertIn(b"bounds=", patch)
        self.assertIn(b"visualOffsetAdjustment=", patch)
        self.assertNotIn(b"Log.d(", patch)
        self.assertNotIn(b"System.out", patch)
        self.assertNotIn(b"Handler.postDelayed", patch)
        removed_lines = [
            line for line in patch.splitlines()
            if line.startswith(b"-") and not line.startswith(b"---")
        ]
        self.assertEqual(removed_lines, [], "diagnostic patch must not remove functional source")

    def test_provenance_binds_source_contract_and_rejects_runtime_claim(self) -> None:
        provenance = json.loads(PROVENANCE_PATH.read_text(encoding="utf-8"))
        self.assertEqual(provenance["schema"], "meomeoplayer.quickstep-landscape-recents-diagnostics.provenance.v2")
        self.assertEqual(provenance["status"], "REVIEWED_SOURCE_PATCH_ONLY")
        self.assertEqual(provenance["source_contract"]["patch_sha256"], helper.PATCH_SHA256)
        self.assertEqual(
            provenance["source_contract"]["helper_sha256"],
            helper.sha256_file(HELPER_PATH),
        )
        self.assertEqual(
            provenance["source_contract"]["files"]["recents_view"]["postimage_sha256"],
            helper.SOURCE_CONTRACT["recents_view"]["postimage_sha256"],
        )
        self.assertEqual(
            provenance["source_contract"]["files"]["touch_interaction_service"]["postimage_sha256"],
            helper.SOURCE_CONTRACT["touch_interaction_service"]["postimage_sha256"],
        )
        self.assertFalse(provenance["claims"]["runtime_verified"])
        self.assertFalse(provenance["claims"]["build_verified"])
        self.assertFalse(provenance["claims"]["layout_fix_claimed"])
        self.assertTrue(provenance["policy"]["on_demand_only"])
        self.assertFalse(provenance["policy"]["continuous_logging"])
        self.assertNotIn("/Users/", PROVENANCE_PATH.read_text(encoding="utf-8"))

    @unittest.skipUnless(
        RECENTS_BASE_SOURCE.is_file() and TOUCH_SERVICE_PREIMAGE.is_file(),
        "Q diagnostic source fixtures are unavailable",
    )
    def test_apply_idempotence_and_full_reentry_round_trip(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-diagnostics-") as temp:
            root = Path(temp)
            destinations = copy_source_fixture(root)
            first_report = root / "diagnostics-first.json"
            first = helper.apply(root, PATCH_PATH, dry_run=False, report=first_report)
            self.assertEqual(first["status"], "applied")
            self.assertEqual(
                helper.sha256_file(destinations["recents_view"]),
                helper.SOURCE_CONTRACT["recents_view"]["postimage_sha256"],
            )
            self.assertEqual(
                helper.sha256_file(destinations["touch_interaction_service"]),
                helper.SOURCE_CONTRACT["touch_interaction_service"]["postimage_sha256"],
            )

            second = helper.apply(root, PATCH_PATH, dry_run=False, report=root / "diagnostics-second.json")
            self.assertEqual(second["status"], "already_applied")

            reentry = helper.prepare_for_reentry(
                root,
                PATCH_PATH,
                existing_report=first_report,
                report=root / "diagnostics-reentry.json",
                dry_run=False,
                allow_absent=False,
            )
            self.assertEqual(reentry["status"], "reversed_for_reentry")
            self.assertEqual(
                helper.sha256_file(destinations["recents_view"]),
                helper.SOURCE_CONTRACT["recents_view"]["preimage_sha256"],
            )
            self.assertEqual(
                helper.sha256_file(destinations["touch_interaction_service"]),
                helper.SOURCE_CONTRACT["touch_interaction_service"]["preimage_sha256"],
            )

            final = helper.apply(root, PATCH_PATH, dry_run=False, report=root / "diagnostics-final.json")
            self.assertEqual(final["status"], "applied")
            self.assertEqual(
                helper.sha256_file(destinations["recents_view"]),
                helper.SOURCE_CONTRACT["recents_view"]["postimage_sha256"],
            )
            self.assertEqual(
                helper.sha256_file(destinations["touch_interaction_service"]),
                helper.SOURCE_CONTRACT["touch_interaction_service"]["postimage_sha256"],
            )

    @unittest.skipUnless(
        RECENTS_LEGACY_BALANCE_POSTIMAGE.is_file() and TOUCH_SERVICE_PREIMAGE.is_file(),
        "legacy diagnostic source fixtures are unavailable",
    )
    def test_legacy_v1_diagnostic_pair_reverses_with_archived_patch_and_lineage(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-diagnostics-legacy-") as temp:
            root = Path(temp)
            recents = root / RECENTS_RELATIVE
            service = root / TOUCH_SERVICE_RELATIVE
            recents.parent.mkdir(parents=True, exist_ok=True)
            service.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(RECENTS_LEGACY_BALANCE_POSTIMAGE, recents)
            shutil.copy2(TOUCH_SERVICE_PREIMAGE, service)
            legacy_patch = helper.resolve_legacy_patch_path()
            helper.patch_command(root, legacy_patch, dry_run=False)
            legacy_receipt = {
                "schema": helper.REPORT_SCHEMA,
                "status": "applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_before_sha256": helper.LEGACY_SOURCE_CONTRACT["recents_view"]["preimage_sha256"],
                "source_after_sha256": helper.LEGACY_SOURCE_CONTRACT["recents_view"]["postimage_sha256"],
                "source_files": {
                    name: {
                        "relative": str(row["relative"]),
                        "before_sha256": row["preimage_sha256"],
                        "after_sha256": row["postimage_sha256"],
                        "preimage_sha256": row["preimage_sha256"],
                        "postimage_sha256": row["postimage_sha256"],
                    }
                    for name, row in helper.LEGACY_SOURCE_CONTRACT.items()
                },
                # The historical receipt kept the original unsuffixed path;
                # the archived V1 file is only the immutable reverse payload.
                "patch_relative": str(helper.PATCH_RELATIVE),
                "patch_sha256": helper.LEGACY_PATCH_SHA256,
                "policy": dict(helper.DIAGNOSTIC_POLICY),
                "diagnostic_only": True,
                "runtime_claim": False,
                "build_claim": False,
            }
            receipt_path = root / "legacy.json"
            receipt_path.write_text(json.dumps(legacy_receipt, sort_keys=True) + "\n", encoding="utf-8")
            record = helper.prepare_for_reentry(
                root, PATCH_PATH, existing_report=receipt_path, report=root / "reentry.json",
                dry_run=False, allow_absent=False,
            )
            self.assertTrue(record["lineage"]["migration_required"])
            self.assertEqual(
                helper.sha256_file(recents),
                helper.LEGACY_SOURCE_CONTRACT["recents_view"]["preimage_sha256"],
            )
            self.assertEqual(
                helper.sha256_file(service),
                helper.LEGACY_SOURCE_CONTRACT["touch_interaction_service"]["preimage_sha256"],
            )

    @unittest.skipUnless(
        RECENTS_BASE_SOURCE.is_file() and TOUCH_SERVICE_PREIMAGE.is_file(),
        "Q diagnostic source fixtures are unavailable",
    )
    def test_mixed_or_tampered_sources_are_rejected_before_patch(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-diagnostics-reject-") as temp:
            root = Path(temp)
            destinations = copy_source_fixture(root)
            # The two source files are deliberately at different states at the boundary.
            patched_service = destinations["touch_interaction_service"]
            patched_service.write_text(
                patched_service.read_text(encoding="utf-8").replace(
                    "import android.view.MotionEvent;",
                    "import android.view.MotionEvent;\n// tampered fixture",
                    1,
                ),
                encoding="utf-8",
            )
            with self.assertRaises(helper.PatchError):
                helper.apply(root, PATCH_PATH, dry_run=False, report=root / "rejected.json")
            self.assertEqual(
                helper.sha256_file(destinations["recents_view"]),
                helper.SOURCE_CONTRACT["recents_view"]["preimage_sha256"],
            )

    @unittest.skipUnless(
        RECENTS_BASE_SOURCE.is_file() and TOUCH_SERVICE_PREIMAGE.is_file(),
        "Q diagnostic source fixtures are unavailable",
    )
    def test_dump_route_and_labels_are_present_only_after_source_application(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-diagnostics-route-") as temp:
            root = Path(temp)
            destinations = copy_source_fixture(root)
            helper.apply(root, PATCH_PATH, dry_run=False, report=root / "route.json")
            recents = destinations["recents_view"].read_text(encoding="utf-8")
            service = destinations["touch_interaction_service"].read_text(encoding="utf-8")
            self.assertIn("public void dumpLandscapeGridBalance(PrintWriter pw, String prefix)", recents)
            for label in (
                "showAsGrid=", "gridOnlyOverview=", "deviceIsTablet=", "deviceIsLandscape=",
                "largeTaskCount=", "balanceEnabled=", "gridProgress=", "rtl=",
                "landscapeBalanceOffsetX=", "lastComputedGridSize=", "lastComputedGridTaskSize=",
                "lastComputedTaskSize=", "taskIds=", "bounds=", "gridTranslationX=",
                "landscapeBalanceTranslationX=", "visualOffsetAdjustment=", "clearAll.bounds=",
            ):
                self.assertIn(label, recents)
            self.assertIn("View overviewPanel = createdOverviewContainer.getOverviewPanel();", service)
            self.assertIn("recentsView.dumpLandscapeGridBalance(pw, \"\\t\");", service)
            self.assertIn("overviewPanel.getClass().getName()", service)

    @unittest.skipUnless(
        RECENTS_BASE_SOURCE.is_file() and TOUCH_SERVICE_PREIMAGE.is_file(),
        "Q diagnostic source fixtures are unavailable",
    )
    def test_clean_reentry_preflight_is_explicitly_not_needed(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-diagnostics-clean-") as temp:
            root = Path(temp)
            copy_source_fixture(root)
            record = helper.prepare_for_reentry(
                root,
                PATCH_PATH,
                existing_report=None,
                report=root / "clean-reentry.json",
                dry_run=False,
                allow_absent=True,
            )
            self.assertEqual(record["status"], "not_needed")
            self.assertIsNone(record["prior_receipt_sha256"])

    def test_reentry_requires_the_matching_applied_receipt(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-diagnostics-receipt-") as temp:
            root = Path(temp)
            destinations = copy_source_fixture(root)
            helper.apply(root, PATCH_PATH, dry_run=False, report=root / "first.json")
            with self.assertRaises(helper.PatchError):
                helper.prepare_for_reentry(
                    root,
                    PATCH_PATH,
                    existing_report=None,
                    report=root / "missing-receipt.json",
                    dry_run=False,
                    allow_absent=False,
                )
            self.assertEqual(
                helper.sha256_file(destinations["recents_view"]),
                helper.SOURCE_CONTRACT["recents_view"]["postimage_sha256"],
            )

    @unittest.skipUnless(
        RECENTS_BASE_SOURCE.is_file() and TOUCH_SERVICE_PREIMAGE.is_file(),
        "Q diagnostic source fixtures are unavailable",
    )
    def test_reentry_rejects_symlinked_source_without_mutating_other_sources(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-diagnostics-symlink-") as temp:
            root = Path(temp)
            destinations = copy_source_fixture(root)
            outside = root / "outside-recents.java"
            shutil.copy2(destinations["recents_view"], outside)
            destinations["recents_view"].unlink()
            destinations["recents_view"].symlink_to(outside)
            service_before = helper.sha256_file(destinations["touch_interaction_service"])
            with self.assertRaisesRegex(helper.PatchError, "source is missing or symlinked"):
                helper.prepare_for_reentry(
                    root,
                    PATCH_PATH,
                    existing_report=None,
                    report=root / "reentry.json",
                    dry_run=False,
                    allow_absent=True,
                )
            self.assertTrue(destinations["recents_view"].is_symlink())
            self.assertEqual(
                helper.sha256_file(destinations["touch_interaction_service"]),
                service_before,
            )

    def test_resolve_patch_path_rejects_symlink_before_following_it(self) -> None:
        with tempfile.TemporaryDirectory(prefix="quickstep-landscape-diagnostics-patch-link-") as temp:
            root = Path(temp)
            link = root / "diagnostics.patch"
            link.symlink_to(PATCH_PATH)
            with self.assertRaisesRegex(helper.PatchError, "patch is symlinked"):
                helper.resolve_patch_path(root, link)


if __name__ == "__main__":
    unittest.main()
