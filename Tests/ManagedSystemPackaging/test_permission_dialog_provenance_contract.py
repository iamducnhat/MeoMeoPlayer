from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER_PATH = ROOT / "Scripts/patch-guest-permission-dialog.py"
PACKAGE_PATH = ROOT / "Scripts/package-meomeo-system.py"
FIXTURE = ROOT / "Tests/ManagedSystemPackaging/fixtures/PermissionController-styles.android-16.0.0_r4.xml"


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


helper = load_module("permission_dialog_helper_contract", HELPER_PATH)
packager = load_module("package_meomeo_permission_dialog_contract", PACKAGE_PATH)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


class PermissionDialogProvenanceContractTests(unittest.TestCase):
    def test_package_validator_binds_receipt_source_and_artifact_inventories(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-permission-provenance-") as directory:
            root = Path(directory)
            aosp = root / "aosp"
            styles = aosp / helper.STYLES_RELATIVE
            styles.parent.mkdir(parents=True)
            styles.write_bytes(FIXTURE.read_bytes())
            module = aosp / helper.MODULE_RELATIVE
            subprocess.run(["git", "init", "-q", str(module)], check=True)
            subprocess.run(["git", "-C", str(module), "config", "user.name", "test"], check=True)
            subprocess.run(["git", "-C", str(module), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(module), "add", "PermissionController"], check=True)
            subprocess.run(["git", "-C", str(module), "commit", "-qm", "fixture"], check=True)
            old_revision_checker = helper.module_revision
            helper.module_revision = lambda _root: helper.MODULE_REVISION
            try:
                receipt_value = helper.patch_tree(aosp)
            finally:
                helper.module_revision = old_revision_checker
            receipt = root / helper.PATCH_RECEIPT_FILENAME
            helper.write_report(receipt, receipt_value)
            receipt_sha = sha256_file(receipt)
            helper_sha = sha256_file(HELPER_PATH)
            source_records = {
                "permission-dialog-patch-script": helper_sha,
                "permission-dialog-patch-report": receipt_sha,
                "permission-dialog-patch-report-export": receipt_sha,
                "permission-dialog-styles": helper.STYLES_PATCHED_SHA256,
            }
            guest_fields = {
                "permission_dialog_patch_script_sha256": helper_sha,
                "permission_dialog_patch_report_sha256": receipt_sha,
                "permission_dialog_patch_report_export_sha256": receipt_sha,
                "permission_dialog_styles_sha256": helper.STYLES_PATCHED_SHA256,
            }
            result = packager.validate_permission_dialog_patch_receipt(
                receipt,
                source_records,
                {helper.PATCH_RECEIPT_FILENAME: receipt_sha},
                guest_fields,
            )
            self.assertEqual(result["schema"], helper.PATCH_MARKER)

    def test_package_validator_rejects_tampered_receipt_binding(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-permission-provenance-tamper-") as directory:
            receipt = Path(directory) / helper.PATCH_RECEIPT_FILENAME
            receipt.write_text('{"schema":"wrong"}\n', encoding="utf-8")
            digest = sha256_file(receipt)
            with self.assertRaises(packager.PackagingError):
                packager.validate_permission_dialog_patch_receipt(
                    receipt,
                    {
                        role: digest
                        for role in packager.PERMISSION_DIALOG_SOURCE_ROLES
                    },
                    {helper.PATCH_RECEIPT_FILENAME: digest},
                    {
                        "permission_dialog_patch_script_sha256": digest,
                        "permission_dialog_patch_report_sha256": digest,
                        "permission_dialog_patch_report_export_sha256": digest,
                        "permission_dialog_styles_sha256": digest,
                    },
                )

    def test_package_validator_rejects_checkout_report_not_matching_export(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-permission-provenance-report-") as directory:
            root = Path(directory)
            aosp = root / "aosp"
            styles = aosp / helper.STYLES_RELATIVE
            styles.parent.mkdir(parents=True)
            styles.write_bytes(FIXTURE.read_bytes())
            module = aosp / helper.MODULE_RELATIVE
            subprocess.run(["git", "init", "-q", str(module)], check=True)
            subprocess.run(["git", "-C", str(module), "config", "user.name", "test"], check=True)
            subprocess.run(["git", "-C", str(module), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(module), "add", "PermissionController"], check=True)
            subprocess.run(["git", "-C", str(module), "commit", "-qm", "fixture"], check=True)
            old_revision_checker = helper.module_revision
            helper.module_revision = lambda _root: helper.MODULE_REVISION
            try:
                receipt_value = helper.patch_tree(aosp)
            finally:
                helper.module_revision = old_revision_checker
            receipt = root / helper.PATCH_RECEIPT_FILENAME
            helper.write_report(receipt, receipt_value)
            receipt_sha = sha256_file(receipt)
            helper_sha = sha256_file(HELPER_PATH)
            with self.assertRaisesRegex(packager.PackagingError, "checkout report"):
                packager.validate_permission_dialog_patch_receipt(
                    receipt,
                    {
                        "permission-dialog-patch-script": helper_sha,
                        "permission-dialog-patch-report": "0" * 64,
                        "permission-dialog-patch-report-export": receipt_sha,
                        "permission-dialog-styles": helper.STYLES_PATCHED_SHA256,
                    },
                    {helper.PATCH_RECEIPT_FILENAME: receipt_sha},
                    {
                        "permission_dialog_patch_script_sha256": helper_sha,
                        "permission_dialog_patch_report_sha256": "0" * 64,
                        "permission_dialog_patch_report_export_sha256": receipt_sha,
                        "permission_dialog_styles_sha256": helper.STYLES_PATCHED_SHA256,
                    },
                )


if __name__ == "__main__":
    unittest.main()
