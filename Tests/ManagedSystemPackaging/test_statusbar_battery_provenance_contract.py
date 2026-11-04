#!/usr/bin/env python3
"""Focused tests for the optional high-DPI SystemUI battery receipt."""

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
    spec = importlib.util.spec_from_file_location("package_meomeo_battery_contract", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class StatusBarBatteryProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-statusbar-battery-contract-")
        self.root = Path(self.temp.name)
        self.source_inventory = self.root / "meomeoplayer-source.sha256"
        required = {
            **self.module.GUEST_SOURCE_TREE_PATHS,
            **self.module.GUEST_SOURCE_FILE_PATHS,
        }
        rows = [f"{role} {'a' * 64}  {suffix}\n" for role, suffix in required.items()]
        rows.extend(
            [
                f"systemui-statusbar-battery-patch {self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256}  /srv/source/{self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RELATIVE}\n",
                f"systemui-statusbar-battery-patch-script {self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256}  /srv/source/{self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_RELATIVE}\n",
                "systemui-statusbar-battery-patch-report " + "e" * 64 + "  /srv/source/.meomeoplayer-systemui-statusbar-battery-patch.json\n",
                "systemui-statusbar-battery-patch-report-export " + "f" * 64 + "  /srv/out/meomeoplayer-systemui-statusbar-battery-patch.json\n",
            ]
        )
        self.source_inventory.write_text("".join(rows), encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _payload(self) -> dict[str, object]:
        return {
            "aosp_tag": self.module.AOSP_TAG,
            "contract": {
                "connected_displays_path": "fixed_dp_slot_independent_of_fontScale",
                "consumer": "BatteryViewModel.getStatusBarBatteryHeight",
                "phone_path": "fixed_dp_slot_independent_of_fontScale",
                "renderer_changed": False,
                "resource": "status_bar_battery_unified_icon_height",
            },
            "patch": {
                "path": self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RELATIVE,
                "sha256": self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256,
            },
            "runtime_verified": False,
            "schema": self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_SCHEMA,
            "source_file": {
                "after_sha256": self.module.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_AFTER_SHA256,
                "before_sha256": self.module.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_BEFORE_SHA256,
                "blob_sha1": self.module.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_BLOB_SHA1,
                "path": self.module.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_FILE,
            },
            "source_project": self.module.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT,
            "source_project_revision": self.module.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT_REVISION,
            "source_inventory_roles": dict(self.module.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_INVENTORY_ROLES),
            "status": "applied",
        }

    def _inputs(self, payload: dict[str, object]):
        receipt = self.root / self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        records["systemui-statusbar-battery-patch-report-export"] = receipt_sha
        guest_fields = {
            "systemui_statusbar_battery_patch_script_sha256": records["systemui-statusbar-battery-patch-script"],
            "systemui_statusbar_battery_patch_sha256": records["systemui-statusbar-battery-patch"],
            "systemui_statusbar_battery_patch_status": "applied",
            "systemui_statusbar_battery_source_revision": self.module.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT_REVISION,
            "systemui_statusbar_battery_patch_report_sha256": records["systemui-statusbar-battery-patch-report"],
            "systemui_statusbar_battery_patch_report_export_sha256": receipt_sha,
            "systemui_statusbar_battery_runtime_verified": "false",
        }
        artifacts = {self.module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME: receipt_sha}
        return receipt, records, artifacts, guest_fields

    def test_accepts_reviewed_receipt_and_inventory(self) -> None:
        receipt, records, artifacts, fields = self._inputs(self._payload())
        result = self.module.validate_systemui_statusbar_battery_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(result["status"], "applied")

    def test_rejects_modified_contract(self) -> None:
        payload = copy.deepcopy(self._payload())
        payload["runtime_verified"] = True
        receipt, records, artifacts, fields = self._inputs(payload)
        with self.assertRaisesRegex(self.module.PackagingError, "runtime_verified"):
            self.module.validate_systemui_statusbar_battery_patch_receipt(
                receipt, records, artifacts, fields
            )

    def test_rejects_legacy_connected_display_contract(self) -> None:
        payload = copy.deepcopy(self._payload())
        payload["contract"]["connected_displays_path"] = "status_bar_icon_scale_factor_sp"
        receipt, records, artifacts, fields = self._inputs(payload)
        with self.assertRaisesRegex(self.module.PackagingError, "receipt contract"):
            self.module.validate_systemui_statusbar_battery_patch_receipt(
                receipt, records, artifacts, fields
            )

    def test_rejects_partial_source_inventory(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = source.replace(
            "systemui-statusbar-battery-patch-report-export " + "f" * 64 + "  /srv/out/meomeoplayer-systemui-statusbar-battery-patch.json\n",
            "",
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(self.module.PackagingError, "status-bar battery records must be complete"):
            self.module.parse_guest_source_inventory(self.source_inventory)


if __name__ == "__main__":
    unittest.main()
