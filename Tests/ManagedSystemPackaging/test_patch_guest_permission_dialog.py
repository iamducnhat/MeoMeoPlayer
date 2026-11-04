from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/patch-guest-permission-dialog.py"
FIXTURE = ROOT / "Tests/ManagedSystemPackaging/fixtures/PermissionController-styles.android-16.0.0_r4.xml"
spec = importlib.util.spec_from_file_location("patch_guest_permission_dialog", SCRIPT)
assert spec and spec.loader
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


def sha256(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


class PatchGuestPermissionDialogTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-permission-dialog-")
        self.root = Path(self.temp.name) / "aosp"
        self.styles = self.root / helper.STYLES_RELATIVE
        self.styles.parent.mkdir(parents=True)
        self.base = FIXTURE.read_bytes()
        self.styles.write_bytes(self.base)
        module = self.root / helper.MODULE_RELATIVE
        subprocess.run(["git", "init", "-q", str(module)], check=True)
        subprocess.run(["git", "-C", str(module), "config", "user.name", "test"], check=True)
        subprocess.run(["git", "-C", str(module), "config", "user.email", "test@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(module), "add", "PermissionController"], check=True)
        subprocess.run(["git", "-C", str(module), "commit", "-qm", "fixture"], check=True)
        self.revision = subprocess.run(
            ["git", "-C", str(module), "rev-parse", "HEAD"], check=True,
            capture_output=True, text=True,
        ).stdout.strip()
        self.original_revision = helper.MODULE_REVISION
        helper.MODULE_REVISION = self.revision

    def tearDown(self) -> None:
        helper.MODULE_REVISION = self.original_revision
        self.temp.cleanup()

    def test_real_android16_fixture_is_patched_and_receipted(self) -> None:
        report = self.root / "out" / helper.PATCH_RECEIPT_FILENAME
        result = helper.patch_tree(self.root)
        helper.write_report(report, result)

        self.assertEqual(result["status"], "applied")
        self.assertEqual(result["module_revision"], self.revision)
        self.assertEqual(sha256(self.styles.read_bytes()), helper.STYLES_PATCHED_SHA256)
        text = self.styles.read_text(encoding="utf-8")
        for token in (
            '<item name="android:layout_height">wrap_content</item>',
            '<item name="android:minHeight">@dimen/settingslib_expressive_space_medium4</item>',
            '<item name="android:paddingTop">8dp</item>',
            '<item name="android:paddingBottom">8dp</item>',
            '<item name="android:gravity">center</item>',
            '<item name="android:textAppearance">@style/TextAppearance.SettingsLib.LabelLarge</item>',
            '<item name="android:textAllCaps">false</item>',
        ):
            self.assertIn(token, text)
        self.assertEqual(report.stat().st_mode & 0o777, 0o600)
        receipt = json.loads(report.read_text(encoding="utf-8"))
        self.assertEqual(receipt["schema"], helper.PATCH_MARKER)
        self.assertEqual(receipt["source"]["patched_sha256"], helper.STYLES_PATCHED_SHA256)

    def test_exact_patch_is_idempotent(self) -> None:
        first = helper.patch_tree(self.root)
        second = helper.patch_tree(self.root)
        self.assertEqual(first["status"], "applied")
        self.assertEqual(second["status"], "already_applied")
        self.assertEqual(second["source"]["state"], "already_applied")

    def test_modified_resource_is_rejected_before_write(self) -> None:
        self.styles.write_bytes(self.base.replace(b"8dp</item>", b"9dp</item>", 1))
        before = self.styles.read_bytes()
        with self.assertRaisesRegex(helper.PatchError, "differs from both"):
            helper.patch_tree(self.root)
        self.assertEqual(self.styles.read_bytes(), before)

    def test_wrong_revision_is_rejected(self) -> None:
        helper.MODULE_REVISION = "0" * 40
        before = self.styles.read_bytes()
        with self.assertRaisesRegex(helper.PatchError, "pinned Android 16 r4 revision"):
            helper.patch_tree(self.root)
        self.assertEqual(self.styles.read_bytes(), before)

    def test_tampered_patched_resource_is_rejected(self) -> None:
        helper.patch_tree(self.root)
        self.styles.write_bytes(self.styles.read_bytes().replace(b"<item name=\"android:gravity\">center", b"<item name=\"android:gravity\">end", 1))
        before = self.styles.read_bytes()
        with self.assertRaisesRegex(helper.PatchError, "differs from both"):
            helper.patch_tree(self.root)
        self.assertEqual(self.styles.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
