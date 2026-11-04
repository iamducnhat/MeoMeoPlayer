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
    spec = importlib.util.spec_from_file_location("package_meomeo_scroll_contract", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CompactNotificationScrollProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-compact-notification-scroll-contract-")
        self.root = Path(self.temp.name)
        self.source_inventory = self.root / "meomeoplayer-source.sha256"
        required = {
            **self.module.GUEST_SOURCE_TREE_PATHS,
            **self.module.GUEST_SOURCE_FILE_PATHS,
        }
        rows = [f"{role} {'a' * 64}  {suffix}\n" for role, suffix in required.items()]
        rows.extend(
            [
                f"systemui-compact-notification-scroll-patch {self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256}  /srv/source/{self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RELATIVE}\n",
                f"systemui-compact-notification-scroll-patch-script {self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256}  /srv/source/{self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_RELATIVE}\n",
                "systemui-compact-notification-scroll-patch-report " + "e" * 64 + "  /srv/source/.meomeoplayer-systemui-compact-notification-scroll-patch.json\n",
                "systemui-compact-notification-scroll-patch-report-export " + "f" * 64 + "  /srv/out/meomeoplayer-systemui-compact-notification-scroll-patch.json\n",
            ]
        )
        self.source_inventory.write_text("".join(rows), encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _payload(self) -> dict[str, object]:
        return {
            "aosp_tag": self.module.AOSP_TAG,
            "contract": dict(self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_CONTRACT),
            "patch": {
                "path": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RELATIVE,
                "sha256": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256,
            },
            "runtime_verified": False,
            "schema": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_SCHEMA,
            "source_files": [
                {
                    "after_sha256": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_AFTER_SHA256[path],
                    "before_sha256": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_BEFORE_SHA256[path],
                    "blob_sha1": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_BLOB_SHA1[path],
                    "path": path,
                }
                for path in self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES
            ],
            "source_project": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT,
            "source_project_revision": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT_REVISION,
            "source_inventory_roles": dict(
                self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_INVENTORY_ROLES
            ),
            "status": "applied",
        }

    def _inputs(self, payload: dict[str, object]):
        receipt = self.root / self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        records["systemui-compact-notification-scroll-patch-report-export"] = receipt_sha
        fields = {
            "systemui_compact_notification_scroll_patch_script_sha256": records[
                "systemui-compact-notification-scroll-patch-script"
            ],
            "systemui_compact_notification_scroll_patch_sha256": records[
                "systemui-compact-notification-scroll-patch"
            ],
            "systemui_compact_notification_scroll_patch_status": "applied",
            "systemui_compact_notification_scroll_source_revision": self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT_REVISION,
            "systemui_compact_notification_scroll_patch_report_sha256": records[
                "systemui-compact-notification-scroll-patch-report"
            ],
            "systemui_compact_notification_scroll_patch_report_export_sha256": receipt_sha,
            "systemui_compact_notification_scroll_runtime_verified": "false",
        }
        artifacts = {
            self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME: receipt_sha
        }
        return receipt, records, artifacts, fields

    def test_accepts_reviewed_receipt_and_inventory(self) -> None:
        receipt, records, artifacts, fields = self._inputs(self._payload())
        result = self.module.validate_systemui_compact_notification_scroll_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(result["status"], "applied")

    def test_contract_records_steady_expanded_shade_guard(self) -> None:
        contract = self.module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_CONTRACT
        self.assertEqual(contract["activation_state"], "expanded_shade_only")
        self.assertEqual(
            contract["guarded_states"],
            ["collapsed_shade", "keyguard", "dozing", "expansion_changing"],
        )
        self.assertIn("leading_media_or_header_offsets_remain_stock", contract["height_budget_scope"])

    def test_rejects_modified_budget_contract(self) -> None:
        payload = copy.deepcopy(self._payload())
        payload["contract"]["font_scale_clamped"] = True  # type: ignore[index]
        receipt, records, artifacts, fields = self._inputs(payload)
        with self.assertRaisesRegex(self.module.PackagingError, "contract"):
            self.module.validate_systemui_compact_notification_scroll_patch_receipt(
                receipt, records, artifacts, fields
            )

    def test_rejects_partial_source_inventory(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = source.replace(
            "systemui-compact-notification-scroll-patch-report-export "
            + "f" * 64
            + "  /srv/out/meomeoplayer-systemui-compact-notification-scroll-patch.json\n",
            "",
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "compact notification-scroll records must be complete",
        ):
            self.module.parse_guest_source_inventory(self.source_inventory)


if __name__ == "__main__":
    unittest.main()
