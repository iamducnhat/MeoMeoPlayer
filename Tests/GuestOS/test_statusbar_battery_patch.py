from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "GuestOS/systemui/apply-statusbar-battery-patch.py"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp.patch"
LEGACY_PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp-legacy.patch"
PINNED_FIXTURE = ROOT / "Tests/GuestOS/fixtures/BatteryViewModel.android-16.0.0_r4.kt"


def load_helper():
    spec = importlib.util.spec_from_file_location("systemui_statusbar_battery_patch", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the status-bar battery patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class StatusBarBatteryPatchTests(unittest.TestCase):
    def test_patch_payload_and_source_contract_are_pinned(self) -> None:
        helper = load_helper()
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), helper.PATCH_SHA256)
        self.assertEqual(
            helper.SOURCE_BEFORE_SHA256,
            "9e31c70b48f82b4067bac16addfad6dd615741e13fa283ab8349bc841c93d749",
        )
        self.assertIn("fontScale", PATCH.read_text(encoding="utf-8"))
        self.assertIn("status_bar_battery_unified_icon_height", PATCH.read_text(encoding="utf-8"))
        self.assertIn("TypedValue.deriveDimension", PATCH.read_text(encoding="utf-8"))
        self.assertIn("-import com.android.systemui.statusbar.core.StatusBarConnectedDisplays", PATCH.read_text(encoding="utf-8"))
        self.assertIn("-            return if (StatusBarConnectedDisplays.isEnabled) {", PATCH.read_text(encoding="utf-8"))
        self.assertNotIn("density * fontScale", PATCH.read_text(encoding="utf-8"))

    def test_helper_applies_to_the_pinned_aosp_r4_source(self) -> None:
        helper = load_helper()
        baseline = PINNED_FIXTURE.read_bytes()
        expected_before = "9e31c70b48f82b4067bac16addfad6dd615741e13fa283ab8349bc841c93d749"
        expected_after = "850ce788ea66e9fe2f061a6ef8dec8a5a887a18a4f4d19f54e2faa3d43b726e7"
        self.assertEqual(hashlib.sha256(baseline).hexdigest(), expected_before)
        with tempfile.TemporaryDirectory(prefix="meomeo-statusbar-battery-aosp-r4-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            source = project / helper.SOURCE_FILE
            source.parent.mkdir(parents=True)
            source.write_bytes(baseline)
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.name", "Test"], check=True)
            subprocess.run(["git", "-C", str(project), "add", "."], check=True)
            subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "pinned-aosp-r4-fixture"], check=True)
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", f"HEAD:{helper.SOURCE_FILE}"],
                text=True,
            ).strip()
            patch_copy = root / "battery.patch"
            patch_copy.write_bytes(PATCH.read_bytes())
            report = root / "receipt.json"
            originals = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "SOURCE_FILE": helper.SOURCE_FILE,
                "SOURCE_BLOB_SHA1": helper.SOURCE_BLOB_SHA1,
                "SOURCE_BEFORE_SHA256": helper.SOURCE_BEFORE_SHA256,
                "SOURCE_AFTER_SHA256": helper.SOURCE_AFTER_SHA256,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("battery.patch")
                helper.PATCH_SHA256 = hashlib.sha256(patch_copy.read_bytes()).hexdigest()
                helper.SOURCE_BLOB_SHA1 = blob
                result = helper.apply_patch(root, report, patch_copy)
            finally:
                for name, value in originals.items():
                    setattr(helper, name, value)
            self.assertEqual(result["status"], "applied")
            self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(), expected_after)

    def test_helper_migrates_the_known_022_cached_source(self) -> None:
        helper = load_helper()
        baseline = PINNED_FIXTURE.read_bytes()
        with tempfile.TemporaryDirectory(prefix="meomeo-statusbar-battery-022-migration-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            source = project / helper.SOURCE_FILE
            source.parent.mkdir(parents=True)
            source.write_bytes(baseline)
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.name", "Test"], check=True)
            subprocess.run(["git", "-C", str(project), "add", "."], check=True)
            subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "pinned-aosp-r4-fixture"], check=True)
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", f"HEAD:{helper.SOURCE_FILE}"],
                text=True,
            ).strip()
            current_patch = root / "battery.patch"
            current_patch.write_bytes(PATCH.read_bytes())
            legacy_patch = root / "legacy.patch"
            legacy_patch.write_bytes(LEGACY_PATCH.read_bytes())
            subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "--no-backup-if-mismatch",
                    "-p1",
                    "-d",
                    str(root),
                ],
                input=legacy_patch.read_bytes(),
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            legacy_after = hashlib.sha256(source.read_bytes()).hexdigest()
            self.assertEqual(legacy_after, helper.LEGACY_SOURCE_AFTER_SHA256)
            old_receipt = {
                "schema": helper.REPORT_SCHEMA,
                "status": "applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_project": str(helper.SYSTEMUI_PROJECT),
                "source_project_revision": revision,
                "source_file": {
                    "path": str(helper.SYSTEMUI_PROJECT / helper.SOURCE_FILE),
                    "blob_sha1": blob,
                    "before_sha256": helper.SOURCE_BEFORE_SHA256,
                    "after_sha256": helper.LEGACY_SOURCE_AFTER_SHA256,
                },
                "patch": {"path": "battery.patch", "sha256": helper.LEGACY_PATCH_SHA256},
                "contract": {
                    "consumer": "BatteryViewModel.getStatusBarBatteryHeight",
                    "resource": "status_bar_battery_unified_icon_height",
                    "phone_path": "fixed_dp_slot_independent_of_fontScale",
                    "connected_displays_path": "status_bar_icon_scale_factor_sp",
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
            receipt = root / helper.LEGACY_RECEIPT_FILENAME
            receipt.write_text(json.dumps(old_receipt, sort_keys=True) + "\n", encoding="utf-8")
            originals = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "LEGACY_PATCH_RELATIVE": helper.LEGACY_PATCH_RELATIVE,
                "SOURCE_BLOB_SHA1": helper.SOURCE_BLOB_SHA1,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("battery.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
                helper.LEGACY_PATCH_RELATIVE = Path("legacy.patch")
                helper.SOURCE_BLOB_SHA1 = blob
                result = helper.apply_patch(root, receipt, current_patch, legacy_patch)
            finally:
                for name, value in originals.items():
                    setattr(helper, name, value)
            self.assertEqual(result["status"], "migrated_from_legacy")
            self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(), helper.SOURCE_AFTER_SHA256)
            self.assertTrue((root / helper.LEGACY_RECEIPT_ARCHIVE_FILENAME).is_file())
            migrated_receipt = json.loads(receipt.read_text(encoding="utf-8"))
            self.assertEqual(migrated_receipt["migration"]["legacy_source_after_sha256"], legacy_after)

    def test_helper_applies_and_resumes_fixture(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-statusbar-battery-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            source = project / "BatteryViewModel.kt"
            baseline = "fun height() = 13.sp\n"
            updated = "fun height() = fixedHeight()\n"
            source.write_text(baseline, encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.name", "Test"], check=True)
            subprocess.run(["git", "-C", str(project), "add", "BatteryViewModel.kt"], check=True)
            subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True)
            revision = subprocess.check_output(["git", "-C", str(project), "rev-parse", "HEAD"], text=True).strip()
            blob = subprocess.check_output(["git", "-C", str(project), "rev-parse", "HEAD:BatteryViewModel.kt"], text=True).strip()
            before = hashlib.sha256(baseline.encode()).hexdigest()
            after = hashlib.sha256(updated.encode()).hexdigest()
            patch = root / "battery.patch"
            patch.write_text(
                "--- a/frameworks/base/BatteryViewModel.kt\n"
                "+++ b/frameworks/base/BatteryViewModel.kt\n"
                "@@ -1 +1 @@\n"
                "-fun height() = 13.sp\n"
                "+fun height() = fixedHeight()\n",
                encoding="utf-8",
            )
            report = root / "receipt.json"
            originals = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "SOURCE_FILE": helper.SOURCE_FILE,
                "SOURCE_BLOB_SHA1": helper.SOURCE_BLOB_SHA1,
                "SOURCE_BEFORE_SHA256": helper.SOURCE_BEFORE_SHA256,
                "SOURCE_AFTER_SHA256": helper.SOURCE_AFTER_SHA256,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("battery.patch")
                helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
                helper.SOURCE_FILE = Path("BatteryViewModel.kt")
                helper.SOURCE_BLOB_SHA1 = blob
                helper.SOURCE_BEFORE_SHA256 = before
                helper.SOURCE_AFTER_SHA256 = after
                first = helper.apply_patch(root, report, patch)
                second = helper.apply_patch(root, report, patch)
            finally:
                for name, value in originals.items():
                    setattr(helper, name, value)
            self.assertEqual(first["status"], "applied")
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(source.read_text(encoding="utf-8"), updated)


if __name__ == "__main__":
    unittest.main()
