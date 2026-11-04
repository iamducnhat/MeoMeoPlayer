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
SPEC = importlib.util.spec_from_file_location("package_meomeo_gfxstream_process", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def reviewed_receipt(module) -> dict[str, object]:
    return {
        "schema": module.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_SCHEMA,
        "status": "applied",
        "patch": {
            "path": "/srv/source/new0010-gfxstream-process-metadata.patch",
            "sha256": module.GFXSTREAM_PROCESS_METADATA_PATCH_SHA256,
        },
        "source_project": module.GFXSTREAM_PROCESS_METADATA_SOURCE_PROJECT,
        "source_revision": module.GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION,
        "expected_source_revision": module.GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION,
        "source_revision_match": True,
        "changed_files": [
            {
                "path": module.GFXSTREAM_PROCESS_METADATA_SOURCE_FILE,
                "before_sha256": module.GFXSTREAM_PROCESS_METADATA_SOURCE_BEFORE_SHA256,
                "after_sha256": module.GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
            }
        ],
        "metadata": dict(module.GFXSTREAM_PROCESS_METADATA_RECEIPT_METADATA),
        "verification": {
            "source_sha256": module.GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
            "structural_checks": "passed",
            "runtime_verified": False,
        },
    }


class GfxstreamProcessMetadataProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-gfxstream-process-")
        self.root = Path(self.temp.name)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _inputs(self, payload: dict[str, object]):
        receipt = self.root / MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = digest(receipt)
        base_rows = []
        for role, suffix in {
            **MODULE.GUEST_SOURCE_TREE_PATHS,
            **MODULE.GUEST_SOURCE_FILE_PATHS,
        }.items():
            recorded_path = (
                f"/srv/source/{suffix}"
                if role in MODULE.GUEST_SOURCE_TREE_PATHS
                or role in MODULE.GUEST_SOURCE_SUFFIX_PATHS
                else suffix
            )
            base_rows.append(f"{role} {'a' * 64}  {recorded_path}\n")
        rows = base_rows
        rows.extend(
            [
                f"gfxstream-process-metadata-patch {MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SHA256}  /srv/source/{MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RELATIVE}\n",
                f"gfxstream-process-metadata-patch-script {MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256}  /srv/source/{MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_RELATIVE}\n",
                f"gfxstream-process-metadata-report {receipt_sha}  /srv/source/{MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_REPORT_RELATIVE}\n",
                f"gfxstream-process-metadata-report-export {receipt_sha}  /srv/out/{MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME}\n",
            ]
        )
        source_inventory = self.root / MODULE.GUEST_SOURCE_HASHES_FILENAME
        source_inventory.write_text("".join(rows), encoding="utf-8")
        records = MODULE.parse_guest_source_inventory(source_inventory)
        fields = {
            "gfxstream_process_metadata_patch_script_sha256": MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256,
            "gfxstream_process_metadata_patch_sha256": MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SHA256,
            "gfxstream_process_metadata_status": "applied",
            "gfxstream_process_metadata_source_revision": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION,
            "gfxstream_process_metadata_source_sha256": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
            "gfxstream_process_metadata_report_sha256": receipt_sha,
            "gfxstream_process_metadata_report_export_sha256": receipt_sha,
            "gfxstream_process_metadata_runtime_verified": "false",
        }
        artifacts = {
            MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME: receipt_sha
        }
        return receipt, records, artifacts, fields, source_inventory

    def test_accepts_exact_receipt_and_all_four_source_roles(self) -> None:
        receipt, records, artifacts, fields, _ = self._inputs(reviewed_receipt(MODULE))
        result = MODULE.validate_gfxstream_process_metadata_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(result["source_revision"], MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION)

    def test_rejects_helper_drift_even_when_inventory_hashes_are_rebuilt(self) -> None:
        receipt, records, artifacts, fields, _ = self._inputs(reviewed_receipt(MODULE))
        records["gfxstream-process-metadata-patch-script"] = "b" * 64
        fields["gfxstream_process_metadata_patch_script_sha256"] = "b" * 64
        with self.assertRaisesRegex(MODULE.PackagingError, "helper"):
            MODULE.validate_gfxstream_process_metadata_receipt(
                receipt, records, artifacts, fields
            )

    def test_rejects_tampered_report_after_rebinding_all_report_hashes(self) -> None:
        payload = copy.deepcopy(reviewed_receipt(MODULE))
        payload["metadata"]["vulkan_device_name_override"] = True  # type: ignore[index]
        receipt, records, artifacts, fields, _ = self._inputs(payload)
        receipt_sha = digest(receipt)
        records["gfxstream-process-metadata-report"] = receipt_sha
        records["gfxstream-process-metadata-report-export"] = receipt_sha
        artifacts[MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME] = receipt_sha
        fields["gfxstream_process_metadata_report_sha256"] = receipt_sha
        fields["gfxstream_process_metadata_report_export_sha256"] = receipt_sha
        with self.assertRaisesRegex(MODULE.PackagingError, "metadata"):
            MODULE.validate_gfxstream_process_metadata_receipt(
                receipt, records, artifacts, fields
            )

    def test_parser_rejects_partial_process_metadata_group(self) -> None:
        _receipt, _records, _artifacts, _fields, source_inventory = self._inputs(
            reviewed_receipt(MODULE)
        )
        text = source_inventory.read_text(encoding="utf-8")
        text = "\n".join(
            line
            for line in text.splitlines()
            if not line.startswith("gfxstream-process-metadata-report-export ")
        ) + "\n"
        source_inventory.write_text(text, encoding="utf-8")
        with self.assertRaisesRegex(MODULE.PackagingError, "records must be complete"):
            MODULE.parse_guest_source_inventory(source_inventory)


if __name__ == "__main__":
    unittest.main()
