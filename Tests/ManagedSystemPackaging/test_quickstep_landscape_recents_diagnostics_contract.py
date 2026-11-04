#!/usr/bin/env python3
"""Focused managed-package checks for the on-demand Recents dump receipt."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "package-meomeo-system.py"


def load_packager():
    spec = importlib.util.spec_from_file_location(
        "package_meomeo_landscape_recents_diagnostics_contract", SCRIPT
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class QuickstepLandscapeRecentsDiagnosticsContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(
            prefix="meomeo-landscape-recents-diagnostics-contract-"
        )
        self.root = Path(self.temp.name)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _receipt_payload(self) -> dict[str, object]:
        m = self.module
        return {
            "schema": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_SCHEMA,
            "status": "already_applied",
            "aosp_tag": m.AOSP_TAG,
            "source_before_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
            "source_after_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
            "source_files": {
                "recents_view": {
                    "relative": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_RELATIVE,
                    "before_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
                    "after_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
                    "preimage_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PREIMAGE_SHA256,
                    "postimage_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
                },
                "touch_interaction_service": {
                    "relative": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_RELATIVE,
                    "before_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256,
                    "after_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256,
                    "preimage_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PREIMAGE_SHA256,
                    "postimage_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256,
                },
            },
            "patch_relative": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RELATIVE,
            "patch_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256,
            "policy": dict(m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_POLICY),
            "diagnostic_only": True,
            "runtime_claim": False,
            "build_claim": False,
        }

    def _validation_inputs(
        self,
    ) -> tuple[Path, dict[str, str], dict[str, str], dict[str, str]]:
        m = self.module
        receipt = self.root / m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME
        receipt.write_text(
            json.dumps(self._receipt_payload(), sort_keys=True) + "\n",
            encoding="utf-8",
        )
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records = {
            "quickstep-landscape-recents-diagnostics-patch-script": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256,
            "quickstep-landscape-recents-diagnostics-patch": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256,
            "quickstep-landscape-recents-diagnostics-provenance": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256,
            "quickstep-landscape-recents-diagnostics-patch-report": receipt_sha,
            "quickstep-landscape-recents-diagnostics-patch-report-export": receipt_sha,
            "quickstep-landscape-recents-diagnostics-recents-source": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
            "quickstep-landscape-recents-diagnostics-touch-service-source": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256,
        }
        artifacts = {
            m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME: receipt_sha
        }
        fields = {
            "quickstep_landscape_recents_diagnostics_patch_script_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256,
            "quickstep_landscape_recents_diagnostics_patch_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256,
            "quickstep_landscape_recents_diagnostics_provenance_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256,
            "quickstep_landscape_recents_diagnostics_patch_status": "already_applied",
            "quickstep_landscape_recents_diagnostics_source_before_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_diagnostics_source_after_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_diagnostics_recents_source_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_diagnostics_touch_service_source_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_diagnostics_patch_report_sha256": receipt_sha,
            "quickstep_landscape_recents_diagnostics_patch_report_export_sha256": receipt_sha,
            "quickstep_landscape_recents_diagnostics_runtime_verified": "false",
        }
        return receipt, records, artifacts, fields

    def test_helper_provenance_and_build_script_pin_actual_contract(self) -> None:
        m = self.module
        for relative, expected in (
            (
                m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_RELATIVE,
                m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256,
            ),
            (
                m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RELATIVE,
                m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256,
            ),
            (
                m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_RELATIVE,
                m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256,
            ),
        ):
            self.assertEqual(
                hashlib.sha256((REPO / relative).read_bytes()).hexdigest(), expected
            )
        builder = (REPO / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        self.assertIn("QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT", builder)
        self.assertIn("--prepare-for-reentry", builder)

    def test_packager_accepts_receipt_and_rejects_runtime_claim(self) -> None:
        receipt, records, artifacts, fields = self._validation_inputs()
        validated = self.module.validate_quickstep_landscape_recents_diagnostics_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(validated["status"], "already_applied")
        tampered = dict(self._receipt_payload())
        tampered["runtime_claim"] = True
        receipt.write_text(json.dumps(tampered, sort_keys=True) + "\n", encoding="utf-8")
        tampered_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records["quickstep-landscape-recents-diagnostics-patch-report"] = tampered_sha
        records["quickstep-landscape-recents-diagnostics-patch-report-export"] = tampered_sha
        artifacts[self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME] = tampered_sha
        fields["quickstep_landscape_recents_diagnostics_patch_report_sha256"] = tampered_sha
        fields["quickstep_landscape_recents_diagnostics_patch_report_export_sha256"] = tampered_sha
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "cannot claim build or runtime",
        ):
            self.module.validate_quickstep_landscape_recents_diagnostics_patch_receipt(
                receipt, records, artifacts, fields
            )

    def test_packager_rejects_top_level_preimage_mismatch(self) -> None:
        receipt, records, artifacts, fields = self._validation_inputs()
        tampered = dict(self._receipt_payload())
        tampered["source_before_sha256"] = (
            self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PREIMAGE_SHA256
        )
        receipt.write_text(json.dumps(tampered, sort_keys=True) + "\n", encoding="utf-8")
        tampered_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records["quickstep-landscape-recents-diagnostics-patch-report"] = tampered_sha
        records["quickstep-landscape-recents-diagnostics-patch-report-export"] = tampered_sha
        artifacts[self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME] = tampered_sha
        fields["quickstep_landscape_recents_diagnostics_patch_report_sha256"] = tampered_sha
        fields["quickstep_landscape_recents_diagnostics_patch_report_export_sha256"] = tampered_sha
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "top-level source_before_sha256",
        ):
            self.module.validate_quickstep_landscape_recents_diagnostics_patch_receipt(
                receipt, records, artifacts, fields
            )

    def test_packager_accepts_the_archived_v1_diagnostic_tuple(self) -> None:
        receipt, records, artifacts, fields = self._validation_inputs()
        payload = self._receipt_payload()
        old_preimage = self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_PREIMAGE_SHA256
        old_postimage = self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_POSTIMAGE_SHA256
        payload["patch_sha256"] = self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256
        payload["source_before_sha256"] = old_postimage
        payload["source_after_sha256"] = old_postimage
        payload["source_files"]["recents_view"].update(
            before_sha256=old_postimage,
            after_sha256=old_postimage,
            preimage_sha256=old_preimage,
            postimage_sha256=old_postimage,
        )
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        for role, digest in {
            "quickstep-landscape-recents-diagnostics-patch-script": self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SCRIPT_SHA256,
            "quickstep-landscape-recents-diagnostics-patch": self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256,
            "quickstep-landscape-recents-diagnostics-provenance": self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PROVENANCE_SHA256,
            "quickstep-landscape-recents-diagnostics-recents-source": old_postimage,
        }.items():
            records[role] = digest
        records["quickstep-landscape-recents-diagnostics-patch-report"] = receipt_sha
        records["quickstep-landscape-recents-diagnostics-patch-report-export"] = receipt_sha
        artifacts[self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME] = receipt_sha
        fields.update(
            quickstep_landscape_recents_diagnostics_patch_script_sha256=self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SCRIPT_SHA256,
            quickstep_landscape_recents_diagnostics_patch_sha256=self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256,
            quickstep_landscape_recents_diagnostics_provenance_sha256=self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PROVENANCE_SHA256,
            quickstep_landscape_recents_diagnostics_recents_source_sha256=old_postimage,
            quickstep_landscape_recents_diagnostics_source_before_sha256=old_postimage,
            quickstep_landscape_recents_diagnostics_source_after_sha256=old_postimage,
            quickstep_landscape_recents_diagnostics_patch_report_sha256=receipt_sha,
            quickstep_landscape_recents_diagnostics_patch_report_export_sha256=receipt_sha,
        )
        validated = self.module.validate_quickstep_landscape_recents_diagnostics_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(
            validated["patch_sha256"],
            self.module.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256,
        )

    def test_source_inventory_requires_all_diagnostics_roles(self) -> None:
        m = self.module
        inventory = self.root / "aosp-source.sha256"
        rows = [
            f"{role} {'a' * 64}  {suffix}\n"
            for role, suffix in {
                **m.GUEST_SOURCE_TREE_PATHS,
                **m.GUEST_SOURCE_FILE_PATHS,
            }.items()
        ]
        paths = {
            "quickstep-landscape-recents-diagnostics-patch-script": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_RELATIVE,
            "quickstep-landscape-recents-diagnostics-patch": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RELATIVE,
            "quickstep-landscape-recents-diagnostics-provenance": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_RELATIVE,
            "quickstep-landscape-recents-diagnostics-patch-report": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_RELATIVE,
            "quickstep-landscape-recents-diagnostics-patch-report-export": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_EXPORT_RELATIVE,
            "quickstep-landscape-recents-diagnostics-recents-source": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_RELATIVE,
            "quickstep-landscape-recents-diagnostics-touch-service-source": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_RELATIVE,
        }
        for role, suffix in paths.items():
            rows.append(f"{role} {'b' * 64}  /srv/meomeoplayer/aosp/{suffix}\n")
        inventory.write_text("".join(rows), encoding="utf-8")
        parsed = m.parse_guest_source_inventory(inventory)
        self.assertEqual(
            parsed["quickstep-landscape-recents-diagnostics-patch"], "b" * 64
        )
        missing = "quickstep-landscape-recents-diagnostics-touch-service-source"
        inventory.write_text(
            "".join(line for line in rows if not line.startswith(missing + " ")),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(
            m.PackagingError,
            "landscape Recents diagnostics records must be complete",
        ):
            m.parse_guest_source_inventory(inventory)


if __name__ == "__main__":
    unittest.main()
