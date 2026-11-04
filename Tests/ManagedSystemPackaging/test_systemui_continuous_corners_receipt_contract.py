from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/package-meomeo-system.py"
SPEC = importlib.util.spec_from_file_location(
    "package_meomeo_continuous_corners_contract", SCRIPT
)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def receipt_payload(source_files: tuple[dict[str, str], ...]) -> dict[str, object]:
    return {
        "schema": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_SCHEMA,
        "status": "already_applied",
        "aosp_tag": MODULE.AOSP_TAG,
        "source_project": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT,
        "source_project_revision": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT_REVISION,
        "patch": {
            "path": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RELATIVE,
            "sha256": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256,
        },
        "provenance_path": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_RELATIVE,
        "scope": dict(MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SCOPE),
        "source_files": [dict(record) for record in source_files],
        "runtime_verified": False,
    }


class SystemUIContinuousCornersReceiptContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-systemui-corners-receipt-")
        self.root = Path(self.temp.name)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def inputs(self, payload: dict[str, object]):
        receipt = self.root / MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = digest(receipt)
        records = {
            "systemui-continuous-corners-patch": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256,
            "systemui-continuous-corners-patch-script": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256,
            "systemui-continuous-corners-provenance": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256,
            "systemui-continuous-corners-patch-report": receipt_sha,
            "systemui-continuous-corners-patch-report-export": receipt_sha,
        }
        artifacts = {
            MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME: receipt_sha
        }
        fields = {
            "systemui_continuous_corners_patch_sha256": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256,
            "systemui_continuous_corners_patch_script_sha256": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256,
            "systemui_continuous_corners_provenance_sha256": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256,
            "systemui_continuous_corners_patch_report_sha256": receipt_sha,
            "systemui_continuous_corners_patch_report_export_sha256": receipt_sha,
            "systemui_continuous_corners_source_revision": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT_REVISION,
            "systemui_continuous_corners_patch_status": "already_applied",
            "systemui_continuous_corners_runtime_verified": "false",
        }
        return receipt, records, artifacts, fields

    def test_accepts_exact_footer_successor_11_file_receipt(self) -> None:
        payload = receipt_payload(
            MODULE.SYSTEMUI_CONTINUOUS_CORNERS_FOOTER_SUCCESSOR_SOURCE_FILES
        )
        receipt, records, artifacts, fields = self.inputs(payload)
        result = MODULE.validate_systemui_continuous_corners_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(
            result["source_files"],
            list(MODULE.SYSTEMUI_CONTINUOUS_CORNERS_FOOTER_SUCCESSOR_SOURCE_FILES),
        )

    def test_accepts_original_exact_11_file_receipt(self) -> None:
        payload = receipt_payload(MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILES)
        receipt, records, artifacts, fields = self.inputs(payload)
        result = MODULE.validate_systemui_continuous_corners_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(result["source_files"], list(MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILES))

    def test_rejects_mixed_successor_with_non_footer_hash_change(self) -> None:
        payload = receipt_payload(
            MODULE.SYSTEMUI_CONTINUOUS_CORNERS_FOOTER_SUCCESSOR_SOURCE_FILES
        )
        rows = payload["source_files"]
        assert isinstance(rows, list)
        rows[1] = {**rows[1], "sha256": "f" * 64}  # type: ignore[index]
        receipt, records, artifacts, fields = self.inputs(copy.deepcopy(payload))
        with self.assertRaisesRegex(
            MODULE.PackagingError,
            "reviewed 11-file post-image or exact footer-successor contract",
        ):
            MODULE.validate_systemui_continuous_corners_patch_receipt(
                receipt, records, artifacts, fields
            )


if __name__ == "__main__":
    unittest.main()
