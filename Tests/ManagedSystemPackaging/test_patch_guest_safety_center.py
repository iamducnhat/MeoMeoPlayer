from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/patch-guest-safety-center.py"
spec = importlib.util.spec_from_file_location("patch_guest_safety_center", SCRIPT)
assert spec and spec.loader
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


BASE_CONFIG = b"""<?xml version=\"1.0\" encoding=\"utf-8\"?>
<safety-center-config>
    <safety-sources-config>
        <safety-sources-group id=\"Existing\">
            <dynamic-safety-source id=\"ExistingSource\" packageName=\"com.android.settings\" profile=\"primary_profile_only\" initialDisplayState=\"hidden\"/>
        </safety-sources-group>
    </safety-sources-config>
</safety-center-config>
"""
BASE_STRINGS = b"""<?xml version=\"1.0\" encoding=\"utf-8\"?>
<resources>
  <string name=\"existing\">Existing</string>
</resources>
"""


def sha256(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


class PatchGuestSafetyCenterTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-safety-center-test-")
        self.root = Path(self.temp.name) / "aosp"
        config = self.root / helper.CONFIG_RELATIVE
        strings = self.root / helper.STRINGS_RELATIVE
        config.parent.mkdir(parents=True)
        strings.parent.mkdir(parents=True)
        config.write_bytes(BASE_CONFIG)
        strings.write_bytes(BASE_STRINGS)

        self.original_constants = {
            name: getattr(helper, name)
            for name in (
                "CONFIG_BASE_SHA256",
                "STRINGS_BASE_SHA256",
                "CONFIG_PATCHED_SHA256",
                "STRINGS_PATCHED_SHA256",
            )
        }
        self.config_patched = BASE_CONFIG.replace(
            b"    </safety-sources-config>",
            helper.CONFIG_INSERT.encode() + b"    </safety-sources-config>",
            1,
        )
        self.strings_patched = BASE_STRINGS.replace(
            b"</resources>", helper.STRINGS_INSERT.encode() + b"</resources>", 1
        )
        helper.CONFIG_BASE_SHA256 = sha256(BASE_CONFIG)
        helper.STRINGS_BASE_SHA256 = sha256(BASE_STRINGS)
        helper.CONFIG_PATCHED_SHA256 = sha256(self.config_patched)
        helper.STRINGS_PATCHED_SHA256 = sha256(self.strings_patched)

    def tearDown(self) -> None:
        for name, value in self.original_constants.items():
            setattr(helper, name, value)
        self.temp.cleanup()

    def test_patches_both_pinned_files_and_binds_gms_resources(self) -> None:
        report = self.root / "out" / "safety-center-patch.json"
        result = helper.patch_tree(self.root)
        helper.write_report(report, result)

        self.assertEqual(result["status"], "applied")
        self.assertEqual(result["registrations"]["package"], "com.google.android.gms")
        self.assertEqual(
            (self.root / helper.CONFIG_RELATIVE).read_bytes(), self.config_patched
        )
        self.assertEqual(
            (self.root / helper.STRINGS_RELATIVE).read_bytes(), self.strings_patched
        )
        self.assertEqual(result["source"][0]["original_sha256"], sha256(BASE_CONFIG))
        self.assertEqual(result["source"][1]["original_sha256"], sha256(BASE_STRINGS))
        self.assertEqual(report.read_text(encoding="utf-8").count("AdvancedProtection"), 2)
        config_text = (self.root / helper.CONFIG_RELATIVE).read_text(encoding="utf-8")
        self.assertIn("@com.android.safetycenter.resources:string/", config_text)
        self.assertIn('packageName="com.google.android.gms"', config_text)
        self.assertIn('initialDisplayState="hidden"', config_text)
        self.assertIn('type="hidden"', config_text)

    def test_is_idempotent_for_exact_patched_pair(self) -> None:
        first = helper.patch_tree(self.root)
        second = helper.patch_tree(self.root)
        self.assertEqual(first["status"], "applied")
        self.assertEqual(second["status"], "already_applied")
        self.assertEqual(second["source"][0]["state"], "already_applied")
        self.assertEqual(second["source"][1]["state"], "already_applied")

    def test_rejects_modified_upstream_before_writing_the_pair(self) -> None:
        config = self.root / helper.CONFIG_RELATIVE
        strings = self.root / helper.STRINGS_RELATIVE
        config.write_bytes(BASE_CONFIG.replace(b"ExistingSource", b"ModifiedSource", 1))
        original_strings = strings.read_bytes()
        with self.assertRaisesRegex(helper.PatchError, "refusing modified upstream content"):
            helper.patch_tree(self.root)
        self.assertEqual(strings.read_bytes(), original_strings)

    def test_rejects_partial_application_without_completing_it(self) -> None:
        config = self.root / helper.CONFIG_RELATIVE
        strings = self.root / helper.STRINGS_RELATIVE
        config.write_bytes(self.config_patched)
        original_strings = strings.read_bytes()
        with self.assertRaisesRegex(helper.PatchError, "partially applied"):
            helper.patch_tree(self.root)
        self.assertEqual(strings.read_bytes(), original_strings)


if __name__ == "__main__":
    unittest.main()
