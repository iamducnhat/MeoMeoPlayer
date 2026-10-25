from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts/package-meomeo-system.py"


def load_packager():
    spec = importlib.util.spec_from_file_location("package_meomeo_width_contract", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CompactNotificationWidthProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-compact-notification-width-contract-")
        self.root = Path(self.temp.name)
        self.source_inventory = self.root / "meomeoplayer-source.sha256"
        required = {
            **self.module.GUEST_SOURCE_TREE_PATHS,
            **self.module.GUEST_SOURCE_FILE_PATHS,
        }
        rows = [f"{role} {'a' * 64}  {suffix}\n" for role, suffix in required.items()]
        rows.extend(
            [
                f"systemui-compact-notification-width-patch {self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256}  /srv/source/{self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RELATIVE}\n",
                f"systemui-compact-notification-width-patch-script {self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256}  /srv/source/{self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_RELATIVE}\n",
                "systemui-compact-notification-width-patch-report " + "e" * 64 + "  /srv/source/.meomeoplayer-systemui-compact-notification-width-patch.json\n",
                "systemui-compact-notification-width-patch-report-export " + "f" * 64 + "  /srv/out/meomeoplayer-systemui-compact-notification-width-patch.json\n",
            ]
        )
        self.source_inventory.write_text("".join(rows), encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _payload(self) -> dict[str, object]:
        return {
            "aosp_tag": self.module.AOSP_TAG,
            "contract": dict(self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_CONTRACT),
            "patch": {
                "path": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RELATIVE,
                "sha256": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256,
            },
            "runtime_verified": False,
            "schema": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_SCHEMA,
            "source_file": {
                "after_sha256": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_AFTER_SHA256,
                "before_sha256": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_BEFORE_SHA256,
                "blob_sha1": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_BLOB_SHA1,
                "path": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_FILE,
            },
            "source_project": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT,
            "source_project_revision": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT_REVISION,
            "source_inventory_roles": dict(
                self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_INVENTORY_ROLES
            ),
            "status": "applied",
        }

    def _inputs(self, payload: dict[str, object]):
        receipt = self.root / self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        records["systemui-compact-notification-width-patch-report-export"] = receipt_sha
        guest_fields = {
            "systemui_compact_notification_width_patch_script_sha256": records[
                "systemui-compact-notification-width-patch-script"
            ],
            "systemui_compact_notification_width_patch_sha256": records[
                "systemui-compact-notification-width-patch"
            ],
            "systemui_compact_notification_width_patch_status": "applied",
            "systemui_compact_notification_width_source_revision": self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT_REVISION,
            "systemui_compact_notification_width_patch_report_sha256": records[
                "systemui-compact-notification-width-patch-report"
            ],
            "systemui_compact_notification_width_patch_report_export_sha256": receipt_sha,
            "systemui_compact_notification_width_runtime_verified": "false",
        }
        artifacts = {
            self.module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME: receipt_sha
        }
        return receipt, records, artifacts, guest_fields

    def test_accepts_reviewed_receipt_and_inventory(self) -> None:
        receipt, records, artifacts, fields = self._inputs(self._payload())
        result = self.module.validate_systemui_compact_notification_width_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(result["status"], "applied")

    def test_rejects_modified_contract(self) -> None:
        payload = copy.deepcopy(self._payload())
        payload["contract"]["split_shade_enabled"] = True  # type: ignore[index]
        receipt, records, artifacts, fields = self._inputs(payload)
        with self.assertRaisesRegex(self.module.PackagingError, "contract"):
            self.module.validate_systemui_compact_notification_width_patch_receipt(
                receipt, records, artifacts, fields
            )

    def test_rejects_partial_source_inventory(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = source.replace(
            "systemui-compact-notification-width-patch-report-export "
            + "f" * 64
            + "  /srv/out/meomeoplayer-systemui-compact-notification-width-patch.json\n",
            "",
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "compact notification-width records must be complete",
        ):
            self.module.parse_guest_source_inventory(self.source_inventory)


if __name__ == "__main__":
    unittest.main()
