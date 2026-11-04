#!/usr/bin/env python3
"""Focused managed-package checks for the framework WMS boot-lock contract."""

from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "package-meomeo-system.py"


def load_packager():
    spec = importlib.util.spec_from_file_location("package_meomeo_wms_contract", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class WMSBootLockProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-wms-boot-lock-contract-")
        self.root = Path(self.temp.name)
        self.receipt = self.root / self.module.WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME
        self.source_inventory = self.root / self.module.GUEST_SOURCE_HASHES_FILENAME
        self._write_receipt(self._payload())
        self._write_inventory()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _payload(self) -> dict[str, object]:
        return {
            "schema": self.module.WMS_BOOT_LOCK_PATCH_RECEIPT_SCHEMA,
            "status": "already_applied",
            "aosp_tag": self.module.AOSP_TAG,
            "source_project": self.module.WMS_BOOT_LOCK_SOURCE_PROJECT,
            "source_project_revision": self.module.WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION,
            "source_file": self.module.WMS_BOOT_LOCK_SOURCE_FILE,
            "source_blob_sha1": self.module.WMS_BOOT_LOCK_SOURCE_BLOB_SHA1,
            "source_before_sha256": self.module.WMS_BOOT_LOCK_SOURCE_BEFORE_SHA256,
            "source_after_sha256": self.module.WMS_BOOT_LOCK_SOURCE_AFTER_SHA256,
            "patch": {
                "path": self.module.WMS_BOOT_LOCK_PATCH_RELATIVE,
                "sha256": self.module.WMS_BOOT_LOCK_PATCH_SHA256,
            },
            "runtime_verified": False,
            "observed_source_sha256": self.module.WMS_BOOT_LOCK_SOURCE_AFTER_SHA256,
            "patch_input": "/srv/meomeoplayer/GuestOS/patches/new0012-wms-boot-lock.patch",
            "design": copy.deepcopy(self.module.WMS_BOOT_LOCK_DESIGN),
        }

    def _write_receipt(self, payload: dict[str, object]) -> str:
        self.receipt.write_text(
            json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8"
        )
        return hashlib.sha256(self.receipt.read_bytes()).hexdigest()

    def _write_inventory(self) -> None:
        required = {
            **self.module.GUEST_SOURCE_TREE_PATHS,
            **self.module.GUEST_SOURCE_FILE_PATHS,
        }
        lines = [
            f"{role} {'a' * 64}  {suffix}\n"
            for role, suffix in required.items()
        ]
        receipt_sha = hashlib.sha256(self.receipt.read_bytes()).hexdigest()
        rows = {
            "wms-boot-lock-patch": self.module.WMS_BOOT_LOCK_PATCH_SHA256,
            "wms-boot-lock-patch-script": self.module.WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256,
            "wms-boot-lock-provenance": self.module.WMS_BOOT_LOCK_PROVENANCE_SHA256,
            "wms-boot-lock-patch-report": "e" * 64,
            "wms-boot-lock-patch-report-export": receipt_sha,
            "wms-boot-lock-source": self.module.WMS_BOOT_LOCK_SOURCE_AFTER_SHA256,
        }
        paths = self.module.WMS_BOOT_LOCK_SOURCE_PATHS
        lines.extend(
            f"{role} {digest}  /srv/meomeoplayer/{paths[role]}\n"
            for role, digest in rows.items()
        )
        self.source_inventory.write_text("".join(lines), encoding="utf-8")

    def _inputs(self, payload: dict[str, object] | None = None):
        receipt_sha = self._write_receipt(payload or self._payload())
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        records["wms-boot-lock-patch-report-export"] = receipt_sha
        guest_fields = {
            "wms_boot_lock_patch_script": "/srv/meomeoplayer/GuestOS/patches/apply-wms-boot-lock-patch.py",
            "wms_boot_lock_patch_script_sha256": self.module.WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256,
            "wms_boot_lock_patch": "/srv/meomeoplayer/GuestOS/patches/new0012-wms-boot-lock.patch",
            "wms_boot_lock_patch_sha256": self.module.WMS_BOOT_LOCK_PATCH_SHA256,
            "wms_boot_lock_provenance": "/srv/meomeoplayer/GuestOS/patches/new0012-wms-boot-lock.provenance.json",
            "wms_boot_lock_provenance_sha256": self.module.WMS_BOOT_LOCK_PROVENANCE_SHA256,
            "wms_boot_lock_patch_status": "already_applied",
            "wms_boot_lock_source_revision": self.module.WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION,
            "wms_boot_lock_source_file": "/srv/meomeoplayer/frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java",
            "wms_boot_lock_source_blob_sha1": self.module.WMS_BOOT_LOCK_SOURCE_BLOB_SHA1,
            "wms_boot_lock_source_before_sha256": self.module.WMS_BOOT_LOCK_SOURCE_BEFORE_SHA256,
            "wms_boot_lock_source_after_sha256": self.module.WMS_BOOT_LOCK_SOURCE_AFTER_SHA256,
            "wms_boot_lock_source_sha256": self.module.WMS_BOOT_LOCK_SOURCE_AFTER_SHA256,
            "wms_boot_lock_patch_report": "/srv/meomeoplayer/aosp/.meomeoplayer-wms-boot-lock-patch.json",
            "wms_boot_lock_patch_report_sha256": "e" * 64,
            "wms_boot_lock_patch_report_export": "/srv/meomeoplayer/out/meomeoplayer-wms-boot-lock-patch.json",
            "wms_boot_lock_patch_report_export_sha256": receipt_sha,
            "wms_boot_lock_runtime_verified": "false",
        }
        artifacts = {self.module.WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME: receipt_sha}
        return self.receipt, records, artifacts, guest_fields

    def test_accepts_idempotent_receipt_and_binds_real_postimage(self) -> None:
        receipt, records, artifacts, fields = self._inputs()
        result = self.module.validate_wms_boot_lock_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(result["status"], "already_applied")
        self.assertEqual(records["wms-boot-lock-source"], self.module.WMS_BOOT_LOCK_SOURCE_AFTER_SHA256)

    def test_rejects_tampered_design_or_postimage(self) -> None:
        payload = self._payload()
        payload["design"]["failed_attempt_waiters"] = "retry recursively"  # type: ignore[index]
        receipt, records, artifacts, fields = self._inputs(payload)
        with self.assertRaisesRegex(self.module.PackagingError, "design contract"):
            self.module.validate_wms_boot_lock_patch_receipt(receipt, records, artifacts, fields)

        receipt, records, artifacts, fields = self._inputs()
        records["wms-boot-lock-source"] = "f" * 64
        fields["wms_boot_lock_source_sha256"] = "f" * 64
        with self.assertRaisesRegex(self.module.PackagingError, "reviewed WMS boot-lock source"):
            self.module.validate_wms_boot_lock_patch_receipt(receipt, records, artifacts, fields)

    def test_rejects_missing_or_mixed_role_group(self) -> None:
        lines = self.source_inventory.read_text(encoding="utf-8").splitlines()
        self.source_inventory.write_text(
            "\n".join(line for line in lines if not line.startswith("wms-boot-lock-source ")) + "\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(self.module.PackagingError, "WMS boot-lock records must be complete"):
            self.module.parse_guest_source_inventory(self.source_inventory)

    def test_builder_and_packager_pin_the_final_worker_hashes(self) -> None:
        builder = (REPO / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        self.assertIn(f'WMS_BOOT_LOCK_PATCH_SCRIPT_EXPECTED_SHA256="{self.module.WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256}"', builder)
        self.assertIn(f'WMS_BOOT_LOCK_PATCH_EXPECTED_SHA256="{self.module.WMS_BOOT_LOCK_PATCH_SHA256}"', builder)
        self.assertIn(f'WMS_BOOT_LOCK_PROVENANCE_EXPECTED_SHA256="{self.module.WMS_BOOT_LOCK_PROVENANCE_SHA256}"', builder)
        self.assertIn(self.module.WMS_BOOT_LOCK_SOURCE_AFTER_SHA256, builder)

        # The exported receipt must enter the artifact inventory as well as the
        # source inventory.  Without this binding, the packager could accept a
        # source row that was never emitted by the actual product build.
        self.assertIn(
            "meomeoplayer-wms-boot-lock-patch.json \\",
            builder,
        )

    def test_source_inventory_accepts_builder_absolute_paths(self) -> None:
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        self.assertEqual(
            set(self.module.WMS_BOOT_LOCK_SOURCE_ROLES),
            set(self.module.WMS_BOOT_LOCK_SOURCE_ROLES) & set(records),
        )
        self.assertEqual(
            records["wms-boot-lock-source"],
            self.module.WMS_BOOT_LOCK_SOURCE_AFTER_SHA256,
        )


if __name__ == "__main__":
    unittest.main()
