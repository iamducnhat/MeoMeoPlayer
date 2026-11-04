from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "package-meomeo-system.py"
SPEC = importlib.util.spec_from_file_location("package_meomeo_volume_panel", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def reviewed_receipt(module) -> dict[str, object]:
    return {
        "aosp_tag": module.AOSP_TAG,
        "design": dict(module.SYSTEMUI_VOLUME_PANEL_CONTRACT),
        "schema": module.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_SCHEMA,
        "source": [
            {
                "path": module.SYSTEMUI_VOLUME_PANEL_ROOT_RELATIVE,
                "sha256_before": module.SYSTEMUI_VOLUME_PANEL_ROOT_BASE_SHA256,
                "sha256_after": module.SYSTEMUI_VOLUME_PANEL_ROOT_PATCHED_SHA256,
                "state": "base",
            },
            {
                "path": module.SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_RELATIVE,
                "sha256_before": module.SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_BASE_SHA256,
                "sha256_after": module.SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_PATCHED_SHA256,
                "state": "base",
            },
        ],
        "status": "applied",
    }


class PackageVolumePanelProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-package-volume-panel-")
        self.root = Path(self.temp.name)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _inputs(self, payload: dict[str, object]):
        receipt = self.root / MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = digest(receipt)
        rows = [
            f"{role} {'a' * 64}  {suffix}\n"
            for role, suffix in {
                **MODULE.GUEST_SOURCE_TREE_PATHS,
                **MODULE.GUEST_SOURCE_FILE_PATHS,
            }.items()
        ]
        rows.extend(
            [
                f"volume-panel-patch-script {MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_SCRIPT_SHA256}  /srv/source/{MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_SCRIPT_RELATIVE}\n",
                f"volume-panel-patch-report {receipt_sha}  /srv/source/{MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_REPORT_RELATIVE}\n",
                f"volume-panel-patch-report-export {receipt_sha}  /srv/out/{MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME}\n",
            ]
        )
        source_inventory = self.root / MODULE.GUEST_SOURCE_HASHES_FILENAME
        source_inventory.write_text("".join(rows), encoding="utf-8")
        records = MODULE.parse_guest_source_inventory(source_inventory)
        fields = {
            "volume_panel_patch_script_sha256": MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_SCRIPT_SHA256,
            "volume_panel_patch_report_sha256": receipt_sha,
            "volume_panel_patch_report_export_sha256": receipt_sha,
        }
        artifacts = {MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME: receipt_sha}
        return receipt, records, artifacts, fields, source_inventory

    def test_accepts_reviewed_receipt_and_binds_all_three_roles(self) -> None:
        receipt, records, artifacts, fields, _ = self._inputs(reviewed_receipt(MODULE))
        result = MODULE.validate_systemui_volume_panel_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(result["status"], "applied")

    def test_rejects_partial_source_inventory(self) -> None:
        receipt, _records, _artifacts, _fields, source_inventory = self._inputs(
            reviewed_receipt(MODULE)
        )
        text = source_inventory.read_text(encoding="utf-8")
        text = text.replace(
            f"volume-panel-patch-report-export {digest(receipt)}  /srv/out/{MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME}\n",
            "",
        )
        source_inventory.write_text(text, encoding="utf-8")
        with self.assertRaisesRegex(
            MODULE.PackagingError,
            "Volume Panel records must be complete",
        ):
            MODULE.parse_guest_source_inventory(source_inventory)

    def test_rejects_tampered_contract_even_when_hash_bindings_are_rebuilt(self) -> None:
        payload = copy.deepcopy(reviewed_receipt(MODULE))
        payload["design"]["output_card_icon_bounded_at_48dp"] = False  # type: ignore[index]
        receipt, records, artifacts, fields, _ = self._inputs(payload)
        receipt_sha = digest(receipt)
        records["volume-panel-patch-report"] = receipt_sha
        records["volume-panel-patch-report-export"] = receipt_sha
        artifacts[MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME] = receipt_sha
        fields["volume_panel_patch_report_sha256"] = receipt_sha
        fields["volume_panel_patch_report_export_sha256"] = receipt_sha
        with self.assertRaisesRegex(MODULE.PackagingError, "design"):
            MODULE.validate_systemui_volume_panel_patch_receipt(
                receipt, records, artifacts, fields
            )


if __name__ == "__main__":
    unittest.main()
