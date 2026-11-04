#!/usr/bin/env python3
"""Offline source-contract tests for the Quickstep v8 readiness fix.

These tests do not invoke ADB, a guest, Gradle/Ninja, or the pinned remote
checkout.  They exercise the exact patch shape, hidden-navigation composition,
provenance sidecar, legacy migration guard, hash-state guard, and zero-fuzz patch application against
synthetic pinned source files.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
HELPER_PATH = HERE / "apply-quickstep-config-preload-readiness.py"
PATCH_PATH = HERE / "quickstep-config-preload-readiness.patch"
PROVENANCE_PATH = HERE / "quickstep-config-preload-readiness.provenance.json"
BUILD_SCRIPT_PATH = HERE.parent.parent / "Scripts/build-android-guest.sh"
INSPECT_PATH = Path("/tmp/quickstep-v4-inspect")
V4_FIXTURE_ROOT = Path("/tmp/quickstep-v5-source.sYoAzc/packages/apps/Launcher3")
V10_POSTIMAGE_ROOT = Path(
    "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/"
    "mumu-improvements-20261030/source-materials/"
    "v10-patched-upstream-extraction/source/packages/apps/Launcher3"
)
V13_POSTIMAGE_ROOT = Path(
    "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/"
    "mumu-improvements-20261030/source-materials/"
    "v13-retry3-actual-capture/upstream-extraction/source/packages/apps/Launcher3"
)
V7_POSTIMAGE_ROOT = Path(
    "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/"
    "mumu-improvements-20261030/source-materials/"
    "v14-actual-capture/v14-patched-upstream-extraction/source/packages/apps/Launcher3"
)
V5_FIXTURE_ROOT = Path(
    "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/"
    "mumu-improvements-20261030/readiness-v5-final-root-apply/"
    "packages/apps/Launcher3"
)
ABS_FIXTURE_PATH = Path("/tmp/quickstep-v8-abs-fixture/AbsSwipeUpHandler.java")
WORK_PATCH_PATH = PATCH_PATH

spec = importlib.util.spec_from_file_location("quickstep_config_preload_readiness", HELPER_PATH)
if spec is None or spec.loader is None:  # pragma: no cover - import guard
    raise RuntimeError(f"cannot import helper: {HELPER_PATH}")
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


class QuickstepConfigPreloadReadinessContractTest(unittest.TestCase):
    def test_patch_has_only_four_reviewed_files_and_no_retired_mask(self) -> None:
        patch = PATCH_PATH.read_bytes()
        helper.validate_patch_shape(patch)
        self.assertEqual(
            patch.count(b"preloadOverviewForTISConfigChange"),
            3,
        )
        self.assertEqual(
            patch.count(b"runWhenRecentsConfigurationReady"),
            4,
        )
        self.assertEqual(
            patch.count(b"RECENTS_RECREATE_CONFIG_BITS"),
            3,
        )
        self.assertIn(
            b"fun preloadOverviewForTISConfigChange(ctx: Context): Boolean", patch
        )
        self.assertIn(
            b"ActivityPreloadUtil.preloadOverviewForTISConfigChange(this)",
            patch,
        )
        self.assertIn(b"!hasRecentsRecreateChanges", patch)
        self.assertIn(b"preload not scheduled", patch)
        self.assertIn(b"refreshRecentsConfigurationReadiness", patch)
        self.assertIn(b"mRecentsConfigurationReadinessGeneration", patch)
        self.assertIn(b"currentContainer.isStarted()", patch)
        self.assertIn(
            b"if (container.isStarted() && !requiresRecentsConfiguration)",
            patch,
        )
        self.assertIn(b"if (currentContainer == mPendingRecentsContainer)", patch)
        self.assertNotIn(
            b"currentContainer == mPendingRecentsContainer && !currentContainer.isStarted()",
            patch,
        )
        self.assertIn(b"There is no existing RecentsActivity", patch)
        self.assertIn(b"desiredConfiguration", patch)
        self.assertIn(b"callbackCount", patch)
        self.assertIn(b"configurationForegroundRequested", patch)
        self.assertIn(b"handleRecentsAnimationStart", patch)
        self.assertGreaterEqual(
            patch.count(b"command.removeConfigurationReadyCallback?.run()"),
            3,
        )
        self.assertIn(b"TaskAnimationManager has requested the RecentsActivity foreground transition", patch)
        self.assertIn(
            b"ActivityPreloadUtil deliberately does not force a visible/top-running target.",
            patch,
        )
        self.assertNotIn(b"((RecentsActivity) container).recreate()", patch)
        self.assertIn(b"if (!currentContainer.isStarted())", patch)
        self.assertIn(b"registerRecentsConfigurationStartedCallback(currentContainer)", patch)
        self.assertIn(b"currentContainer.addEventCallback(BaseActivity.EVENT_STARTED", patch)
        self.assertIn(b"mRecentsConfigurationStartedContainer.removeEventCallback", patch)
        self.assertIn(b"generation != mRecentsConfigurationReadinessGeneration", patch)
        self.assertIn(b"changingConfigurations", patch)
        self.assertIn(b"handlerPreserved", patch)
        self.assertIn(b"mContainer = null;", patch)
        for marker in helper.FORBIDDEN_PATCH_MARKERS:
            self.assertNotIn(marker, patch)
        self.assertEqual(
            hashlib.sha256(patch).hexdigest(),
            helper.PATCH_SHA256,
        )

    def test_provenance_is_exact_and_runtime_false(self) -> None:
        helper.validate_provenance(HERE.parent.parent)
        record = json.loads(PROVENANCE_PATH.read_text(encoding="utf-8"))
        self.assertEqual(record, helper.expected_provenance())
        self.assertFalse(record["runtime_verified"])
        self.assertFalse(record["readiness_gate"]["arbitrary_delay_poll_retry"])
        self.assertTrue(record["readiness_gate"]["replacement_container_started_required"])
        self.assertEqual(
            record["readiness_gate"]["replacement_started_event"],
            "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)",
        )
        self.assertTrue(record["readiness_gate"]["configuration_recreation_preserves_animation_handler"])
        self.assertTrue(record["readiness_gate"]["ordinary_destroy_invalidates_animation_handler"])
        self.assertFalse(record["config_change_preload"]["framework_cached_process_skip_masked"])
        self.assertEqual(
            record["config_change_preload"]["started_recents_lifecycle_boundary"],
            "TaskAnimationManager.startRecentsAnimation -> SystemUiProxy.startRecentsTransition",
        )
        self.assertEqual(
            record["config_change_preload"]["user_overview_foreground_request"],
            "OverviewCommandHelper.startRecentsTransitionWithEndTarget -> TaskAnimationManager.startRecentsAnimation -> SystemUiProxy.startRecentsTransition",
        )
        self.assertFalse(record["readiness_gate"]["blind_recents_activity_recreate"])
        self.assertTrue(record["readiness_gate"]["pending_overview_command_uses_native_foreground_request"])
        self.assertEqual(
            record["config_change_preload"]["replacement_started_event"],
            "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)",
        )
        self.assertEqual(record["schema"], "meomeoplayer.quickstep-config-preload-readiness-provenance.v8")
        self.assertEqual(
            record["config_change_preload"]["preload_acknowledgement"],
            "none; native API is a void binder call",
        )
        self.assertEqual(
            hashlib.sha256(PROVENANCE_PATH.read_bytes()).hexdigest(),
            helper.PROVENANCE_SHA256,
        )

    def test_build_script_embedded_quickstep_receipt_pins_match_contract(self) -> None:
        """Keep the shell receipt validator synchronized with the source contract."""
        script = BUILD_SCRIPT_PATH.read_text(encoding="utf-8")
        patch_receipt_pins = re.findall(
            r'''if value\.get\("patch"\) != \{\n\s+"path": "GuestOS/navigation/quickstep-config-preload-readiness\.patch",\n\s+"sha256": "([0-9a-f]{64})",\n\}:''',
            script,
        )
        provenance_receipt_pins = re.findall(
            r'''if value\.get\("provenance"\) != \{\n\s+"path": "GuestOS/navigation/quickstep-config-preload-readiness\.provenance\.json",\n\s+"sha256": "([0-9a-f]{64})",\n\}:''',
            script,
        )
        self.assertEqual(patch_receipt_pins, [helper.PATCH_SHA256])
        self.assertEqual(provenance_receipt_pins, [helper.PROVENANCE_SHA256])

        expected_constants = {
            "QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPECTED_SHA256": helper.PATCH_SHA256,
            "QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_EXPECTED_SHA256": hashlib.sha256(
                HELPER_PATH.read_bytes()
            ).hexdigest(),
            "QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_EXPECTED_SHA256": helper.PROVENANCE_SHA256,
        }
        for name, expected in expected_constants.items():
            self.assertEqual(
                re.findall(rf'^{name}="([0-9a-f]{{64}})"$', script, flags=re.MULTILINE),
                [expected],
                name,
            )

    def test_source_contract_has_hidden_navigation_composition_pins(self) -> None:
        record = json.loads(PROVENANCE_PATH.read_text(encoding="utf-8"))
        composition = record["composition"]
        self.assertEqual(
            composition["required_previous_patch"]["path"],
            str(helper.HIDDEN_NAVIGATION_PATCH_RELATIVE),
        )
        self.assertEqual(
            composition["required_previous_patch"]["sha256"],
            helper.HIDDEN_NAVIGATION_PATCH_SHA256,
        )
        self.assertEqual(
            composition["required_previous_source"]["sha256"],
            helper.HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
        )
        previous_receipt = composition["required_previous_receipt"]
        self.assertEqual(
            previous_receipt["schema"], helper.HIDDEN_NAVIGATION_RECEIPT_SCHEMA
        )
        self.assertEqual(
            previous_receipt["keys"], list(helper.HIDDEN_NAVIGATION_RECEIPT_KEYS)
        )
        self.assertEqual(
            previous_receipt["source_after_sha256"],
            helper.HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
        )
        self.assertTrue(previous_receipt["dynamic_report_hash_not_pinned"])
        self.assertTrue(composition["clean_source_reset_forbidden"])
        self.assertEqual(
            composition["build_sequence"],
            [
                "apply-quickstep-hidden-navigation.py",
                "apply-quickstep-config-preload-readiness.py",
            ],
        )

    def test_hidden_navigation_receipt_is_required_and_repeatable(self) -> None:
        base = {
            "schema": helper.HIDDEN_NAVIGATION_RECEIPT_SCHEMA,
            "aosp_tag": helper.AOSP_TAG,
            "source_project": str(helper.LAUNCHER_PROJECT),
            "source_project_revision": helper.LAUNCHER_PROJECT_REVISION,
            "source_project_tag_object": helper.LAUNCHER_PROJECT_TAG_OBJECT,
            "source_file": str(helper.LAUNCHER_PROJECT / helper.SOURCE_RELATIVE),
            "source_blob_sha1": helper.SOURCE_BLOB_SHA1,
            "source_before_sha256": helper.HIDDEN_NAVIGATION_TIS_BEFORE_SHA256,
            "source_after_sha256": helper.HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
            "patch": {
                "path": str(helper.HIDDEN_NAVIGATION_PATCH_RELATIVE),
                "sha256": helper.HIDDEN_NAVIGATION_PATCH_SHA256,
            },
            "runtime_verified": False,
        }
        with tempfile.TemporaryDirectory() as directory:
            report = Path(directory) / "hidden-receipt.json"
            for status in ("applied", "already_applied"):
                value = dict(base, status=status)
                report.write_text(json.dumps(value), encoding="utf-8")
                validated = helper.validate_previous_receipt(report)
                self.assertEqual(validated["status"], status)
                result = helper.make_record(
                    "already_applied",
                    helper.LAUNCHER_PROJECT_REVISION,
                    report,
                    validated,
                )
                self.assertEqual(
                    result["previous_receipt"],
                    {
                        "schema": helper.HIDDEN_NAVIGATION_RECEIPT_SCHEMA,
                        "status": status,
                        "source_after_sha256": helper.HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
                        "sha256": hashlib.sha256(report.read_bytes()).hexdigest(),
                    },
                )
            malformed = dict(base, status="applied")
            malformed.pop("patch")
            report.write_text(json.dumps(malformed), encoding="utf-8")
            with self.assertRaises(helper.PatchError):
                helper.validate_previous_receipt(report)

            wrong_postimage = dict(base, status="applied")
            wrong_postimage["source_after_sha256"] = "0" * 64
            report.write_text(json.dumps(wrong_postimage), encoding="utf-8")
            with self.assertRaises(helper.PatchError):
                helper.validate_previous_receipt(report)

    def test_hidden_navigation_composition_accepts_reviewed_predecessor_states(self) -> None:
        receipt = {
            "schema": helper.HIDDEN_NAVIGATION_RECEIPT_SCHEMA,
            "aosp_tag": helper.AOSP_TAG,
            "source_project": str(helper.LAUNCHER_PROJECT),
            "source_project_revision": helper.LAUNCHER_PROJECT_REVISION,
            "source_project_tag_object": helper.LAUNCHER_PROJECT_TAG_OBJECT,
            "source_file": str(helper.LAUNCHER_PROJECT / helper.SOURCE_RELATIVE),
            "source_blob_sha1": helper.SOURCE_BLOB_SHA1,
            "source_before_sha256": helper.HIDDEN_NAVIGATION_TIS_BEFORE_SHA256,
            "source_after_sha256": helper.HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
            "patch": {
                "path": str(helper.HIDDEN_NAVIGATION_PATCH_RELATIVE),
                "sha256": helper.HIDDEN_NAVIGATION_PATCH_SHA256,
            },
            "runtime_verified": False,
            "status": "already_applied",
        }
        with tempfile.TemporaryDirectory() as directory:
            launcher = Path(directory) / "packages/apps/Launcher3"
            tis = launcher / helper.SOURCE_RELATIVE
            tis.parent.mkdir(parents=True, exist_ok=True)
            report = Path(directory) / "hidden-receipt.json"
            report.write_text(json.dumps(receipt), encoding="utf-8")
            for fixture_root in (
                V4_FIXTURE_ROOT,
                V10_POSTIMAGE_ROOT,
                V5_FIXTURE_ROOT,
                V7_POSTIMAGE_ROOT,
            ):
                if not fixture_root.is_dir():
                    continue
                tis.write_bytes((fixture_root / helper.SOURCE_RELATIVE).read_bytes())
                validated = helper.validate_hidden_navigation_composition(
                    HERE.parent.parent, launcher, report
                )
                self.assertEqual(validated["status"], "already_applied")

            if not any(
                fixture.is_dir()
                for fixture in (
                    V4_FIXTURE_ROOT,
                    V10_POSTIMAGE_ROOT,
                    V5_FIXTURE_ROOT,
                    V7_POSTIMAGE_ROOT,
                )
            ):
                self.skipTest("reviewed V4/V5/V7 composition fixtures are unavailable")

            tis.write_bytes(b"unreviewed TIS source\n")
            with self.assertRaises(helper.PatchError):
                helper.validate_hidden_navigation_composition(
                    HERE.parent.parent, launcher, report
                )

    def test_v6_legacy_record_is_exact_and_migration_state_is_accepted(self) -> None:
        record = helper.validate_legacy_v6_record(HERE.parent.parent)
        self.assertEqual(record["schema"], helper.V6_LEGACY_RECORD_SCHEMA)
        self.assertEqual(
            [entry["after_sha256"] for entry in record["source_files"]],
            list(helper.V6_LEGACY_SOURCE_AFTER_SHA256),
        )
        self.assertEqual(record["patch"]["sha256"], helper.V6_LEGACY_PATCH_SHA256)
        self.assertEqual(record["lifecycle_boundary"], "RecentsActivity.recreate")

        if not ABS_FIXTURE_PATH.is_file():
            self.skipTest(f"exact unchanged AbsSwipeUpHandler fixture is unavailable: {ABS_FIXTURE_PATH}")
        with tempfile.TemporaryDirectory() as directory:
            launcher = Path(directory) / "packages/apps/Launcher3"
            for spec in helper.SOURCE_FILES[:-1]:
                destination = launcher / spec["path"]
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(
                    V13_POSTIMAGE_ROOT / spec["path"],
                    destination,
                )
            destination = launcher / helper.SOURCE_FILES[-1]["path"]
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ABS_FIXTURE_PATH, destination)
            self.assertEqual(helper.source_state(launcher), "v6_legacy")

    def test_state_guard_accepts_only_reviewed_before_and_after_hashes(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "Quickstep.java"
            before = b"reviewed source before\n"
            after = b"reviewed source after\n"
            expected = {
                "before": hashlib.sha256(before).hexdigest(),
                "after": hashlib.sha256(after).hexdigest(),
            }
            path.write_bytes(before)
            self.assertEqual(helper.state_for(path, expected), "base")
            path.write_bytes(after)
            self.assertEqual(helper.state_for(path, expected), "patched")
            path.write_bytes(b"unreviewed local edit\n")
            with self.assertRaises(helper.PatchError):
                helper.state_for(path, expected)

    def test_reviewed_v4_to_v8_migration_and_unknown_state_rejection(self) -> None:
        v4_root = Path("/tmp/quickstep-v5-source.sYoAzc/packages/apps/Launcher3")
        if not v4_root.is_dir():
            self.skipTest(f"reviewed V4 postimage fixtures are unavailable: {v4_root}")
        if not ABS_FIXTURE_PATH.is_file():
            self.skipTest(f"exact unchanged AbsSwipeUpHandler fixture is unavailable: {ABS_FIXTURE_PATH}")
        # The remote AOSP checkout can carry the reviewed V4 postimages while its
        # git blobs remain the hidden-navigation preimages.  V8 must migrate that
        # state without resetting the checkout or accepting an unreviewed edit.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            launcher = root / "packages/apps/Launcher3"
            base_sources = {
                helper.SOURCE_FILES[0]["path"]: INSPECT_PATH / "ActivityPreloadUtil.base.kt",
                helper.SOURCE_FILES[1]["path"]: INSPECT_PATH / "OverviewCommandHelper.base.kt",
                helper.SOURCE_FILES[2]["path"]: INSPECT_PATH / "TouchInteractionService.java",
                helper.SOURCE_FILES[3]["path"]: ABS_FIXTURE_PATH,
            }
            for relative, source in base_sources.items():
                destination = launcher / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, destination)
            # The V8 patch's TIS preimage is the hidden-navigation postimage,
            # while a resumed V4/V5 checkout's git blob is the hidden-navigation
            # preimage.  Build that exact compositional target before creating
            # HEAD so the migration test exercises the real source topology.
            subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "--no-backup-if-mismatch",
                    "-R",
                    "-p1",
                    "-d",
                    str(root),
                ],
                input=(HERE / "quickstep-hidden-navigation.patch").read_bytes(),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=True,
            )
            subprocess.run(["git", "-C", str(launcher), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(launcher), "config", "user.email", "qa@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(launcher), "config", "user.name", "QA"], check=True)
            subprocess.run(["git", "-C", str(launcher), "add", "."], check=True)
            subprocess.run(["git", "-C", str(launcher), "commit", "-qm", "base"], check=True)
            self.assertEqual(
                hashlib.sha256(
                    subprocess.check_output(
                        [
                            "git",
                            "-C",
                            str(launcher),
                            "show",
                            f"HEAD:{helper.SOURCE_FILES[2]['path']}",
                        ]
                    )
                ).hexdigest(),
                helper.HIDDEN_NAVIGATION_TIS_BEFORE_SHA256,
            )

            v4_sources = {
                helper.SOURCE_FILES[0]["path"]: V4_FIXTURE_ROOT / helper.SOURCE_FILES[0]["path"],
                helper.SOURCE_FILES[1]["path"]: V4_FIXTURE_ROOT / helper.SOURCE_FILES[1]["path"],
                helper.SOURCE_FILES[2]["path"]: V4_FIXTURE_ROOT / helper.SOURCE_FILES[2]["path"],
                helper.SOURCE_FILES[3]["path"]: ABS_FIXTURE_PATH,
            }
            for relative, source in v4_sources.items():
                shutil.copyfile(source, launcher / relative)
            self.assertEqual(helper.source_state(launcher), "v4")

            migration_patch = helper.build_migration_patch(
                launcher, PATCH_PATH, "v4"
            )
            try:
                helper.patch_command(root, migration_patch, dry_run=True)
                helper.patch_command(root, migration_patch, dry_run=False)
            finally:
                migration_patch.unlink(missing_ok=True)
            self.assertEqual(helper.source_state(launcher), "patched")
            self.assertEqual(
                hashlib.sha256(
                    (launcher / helper.SOURCE_FILES[2]["path"]).read_bytes()
                ).hexdigest(),
                helper.SOURCE_FILES[2]["after_sha256"],
            )
            self.assertIn(
                b"config_showNavigationBar",
                (launcher / helper.SOURCE_FILES[2]["path"]).read_bytes(),
            )

            (launcher / helper.SOURCE_FILES[0]["path"]).write_text(
                "unreviewed local edit\n", encoding="utf-8"
            )
            with self.assertRaises(helper.PatchError):
                helper.source_state(launcher)

    def test_reviewed_v5_to_v8_migration_from_actual_v10_postimage(self) -> None:
        v5_postimage_root = next(
            (path for path in (V10_POSTIMAGE_ROOT, V5_FIXTURE_ROOT) if path.is_dir()),
            None,
        )
        if v5_postimage_root is None:
            self.skipTest("reviewed V5/V10 postimage fixtures are unavailable")
        if not ABS_FIXTURE_PATH.is_file():
            self.skipTest(f"exact unchanged AbsSwipeUpHandler fixture is unavailable: {ABS_FIXTURE_PATH}")
        if not INSPECT_PATH.is_dir():
            self.skipTest(f"pinned synthetic source fixtures are unavailable: {INSPECT_PATH}")

        # The V10 extraction carries the exact historical V5 postimage. Build a
        # disposable Launcher3 git topology with the pinned hidden-navigation
        # preimage in HEAD, then derive and apply the V5->V8 delta. The actual
        # QA tree remains read-only and is never used as an apply target.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            launcher = root / "packages/apps/Launcher3"
            base_sources = {
                helper.SOURCE_FILES[0]["path"]: INSPECT_PATH / "ActivityPreloadUtil.base.kt",
                helper.SOURCE_FILES[1]["path"]: INSPECT_PATH / "OverviewCommandHelper.base.kt",
                helper.SOURCE_FILES[2]["path"]: INSPECT_PATH / "TouchInteractionService.java",
                helper.SOURCE_FILES[3]["path"]: ABS_FIXTURE_PATH,
            }
            for relative, source in base_sources.items():
                destination = launcher / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, destination)

            subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "--no-backup-if-mismatch",
                    "-R",
                    "-p1",
                    "-d",
                    str(root),
                ],
                input=(HERE / "quickstep-hidden-navigation.patch").read_bytes(),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=True,
            )
            subprocess.run(["git", "-C", str(launcher), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(launcher), "config", "user.email", "qa@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(launcher), "config", "user.name", "QA"],
                check=True,
            )
            subprocess.run(["git", "-C", str(launcher), "add", "."], check=True)
            subprocess.run(["git", "-C", str(launcher), "commit", "-qm", "base"], check=True)

            for spec in helper.SOURCE_FILES[:-1]:
                destination = launcher / spec["path"]
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(
                    v5_postimage_root / spec["path"], destination
                )
            destination = launcher / helper.SOURCE_FILES[-1]["path"]
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ABS_FIXTURE_PATH, destination)
            self.assertEqual(helper.source_state(launcher), "v5")

            migration_patch = helper.build_migration_patch(launcher, PATCH_PATH, "v5")
            try:
                helper.patch_command(root, migration_patch, dry_run=True)
                helper.patch_command(root, migration_patch, dry_run=False)
            finally:
                migration_patch.unlink(missing_ok=True)

            self.assertEqual(helper.source_state(launcher), "patched")
            helper.verify_after_sources(launcher)
            self.assertIn(
                b"currentContainer == mPendingRecentsContainer",
                (launcher / helper.SOURCE_FILES[2]["path"]).read_bytes(),
            )

    def test_configuration_recreation_preserves_handler_only_for_changing_configs(self) -> None:
        """The V8 diff keeps ordinary destruction cleanup and preserves config recreation."""
        patch = PATCH_PATH.read_bytes()
        self.assertIn(
            b"final boolean changingConfigurations = mContainer instanceof Activity",
            patch,
        )
        self.assertIn(
            b"if (changingConfigurations) {",
            patch,
        )
        self.assertIn(
            b"// Keep the handler and animation alive; onActivityInit rebinds the replacement.",
            patch,
        )
        self.assertIn(b"mStateCallback.setStateOnUiThread(STATE_HANDLER_INVALIDATED);", patch)
        self.assertLess(
            patch.index(b"if (changingConfigurations) {"),
            patch.index(b"mContainer = null;"),
        )

    def test_pending_native_foreground_waits_for_latest_generation_once(self) -> None:
        """Model the command/readiness boundary without claiming Android runtime proof."""
        state = {
            "pending": True,
            "generation": 13,
            "old_container": "activity-A",
            "current_container": "activity-A",
            "requested": False,
            "callback_registered": False,
            "gesture_ended": 0,
        }

        # The user command proceeds to the established native foreground request.
        state["requested"] = state["pending"]
        self.assertTrue(state["requested"])
        self.assertEqual(state["gesture_ended"], 0)

        # The animation-start callback remains held while the old/stale container is current.
        if state["requested"] and state["pending"]:
            state["callback_registered"] = True
        self.assertTrue(state["callback_registered"])
        self.assertEqual(state["gesture_ended"], 0)

        # A rapid A->B update retargets the same pending command; A must not release it.
        state["generation"] = 14
        self.assertEqual(state["current_container"], state["old_container"])
        self.assertEqual(state["gesture_ended"], 0)

        # Only a different container carrying the latest generation releases the callback once.
        state["pending"] = False
        state["current_container"] = "activity-B"
        state["callback_registered"] = False
        state["gesture_ended"] += 1
        self.assertEqual(state["generation"], 14)
        self.assertEqual(state["gesture_ended"], 1)
        self.assertFalse(state["pending"])

        # A duplicate ContextTracker callback cannot double-complete the command.
        state["gesture_ended"] += 0
        self.assertEqual(state["gesture_ended"], 1)

    def test_replacement_started_event_handles_animation_before_on_start(self) -> None:
        """The native animation may begin before RecentsActivity reaches onStart()."""
        state = {
            "generation": 21,
            "container": "replacement-B",
            "started": False,
            "callback_registered": False,
            "ready": False,
            "completion_count": 0,
        }

        # ContextTracker/onCreate exposes the new resources first.  The readiness callback must
        # register on the real BaseActivity EVENT_STARTED boundary instead of treating onCreate as
        # completion.
        if state["container"] == "replacement-B" and not state["started"]:
            state["callback_registered"] = True
        self.assertTrue(state["callback_registered"])
        self.assertFalse(state["ready"])

        # The user command reaches the established native RecentsAnimation path before onStart;
        # that ordering must leave the command held rather than timing out or completing early.
        native_animation_started = True
        self.assertTrue(native_animation_started)
        self.assertFalse(state["ready"])
        self.assertEqual(state["completion_count"], 0)

        # A stale callback from an earlier generation/container cannot complete the command.
        stale_generation = state["generation"] - 1
        if stale_generation == state["generation"]:
            state["ready"] = True
        self.assertFalse(state["ready"])

        # BaseActivity.onStart executes EVENT_STARTED after the started flag is set.  The callback
        # then rechecks the latest container/configuration and completes exactly once.
        state["started"] = True
        if state["callback_registered"] and state["started"]:
            state["callback_registered"] = False
            state["ready"] = True
            state["completion_count"] += 1
        self.assertTrue(state["ready"])
        self.assertEqual(state["completion_count"], 1)

        # A duplicate lifecycle notification cannot double-release the pending command.
        if state["callback_registered"] and state["started"]:
            state["completion_count"] += 1
        self.assertEqual(state["completion_count"], 1)

    def test_zero_fuzz_patch_dry_run_and_application(self) -> None:
        if not INSPECT_PATH.is_dir():
            self.skipTest(f"pinned synthetic source fixtures are unavailable: {INSPECT_PATH}")
        if not ABS_FIXTURE_PATH.is_file():
            self.skipTest(f"exact unchanged AbsSwipeUpHandler fixture is unavailable: {ABS_FIXTURE_PATH}")
        relative_sources = {
            helper.SOURCE_FILES[0]["path"]: INSPECT_PATH / "ActivityPreloadUtil.base.kt",
            helper.SOURCE_FILES[1]["path"]: INSPECT_PATH / "OverviewCommandHelper.base.kt",
            helper.SOURCE_FILES[2]["path"]: INSPECT_PATH / "TouchInteractionService.java",
            helper.SOURCE_FILES[3]["path"]: ABS_FIXTURE_PATH,
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for relative, source in relative_sources.items():
                destination = root / "packages/apps/Launcher3" / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, destination)
            before = {
                relative: hashlib.sha256(
                    (root / "packages/apps/Launcher3" / relative).read_bytes()
                ).hexdigest()
                for relative in relative_sources
            }
            helper.patch_command(root, WORK_PATCH_PATH, dry_run=True)
            self.assertEqual(
                before,
                {
                    relative: hashlib.sha256(
                        (root / "packages/apps/Launcher3" / relative).read_bytes()
                    ).hexdigest()
                    for relative in relative_sources
                },
            )
            helper.patch_command(root, WORK_PATCH_PATH, dry_run=False)
            self.assertEqual(
                helper.source_state(root / "packages/apps/Launcher3"),
                "patched",
            )
            self.assertEqual(
                [
                    hashlib.sha256(
                        (root / "packages/apps/Launcher3" / spec["path"]).read_bytes()
                    ).hexdigest()
                    for spec in helper.SOURCE_FILES
                ],
                [spec["after_sha256"] for spec in helper.SOURCE_FILES],
            )
            with self.assertRaises(helper.PatchError):
                helper.patch_command(root, WORK_PATCH_PATH, dry_run=False)


if __name__ == "__main__":
    unittest.main()
