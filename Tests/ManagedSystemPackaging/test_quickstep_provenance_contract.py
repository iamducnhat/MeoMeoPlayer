#!/usr/bin/env python3
"""Focused tests for the Android 16 Quickstep export contract."""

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
    spec = importlib.util.spec_from_file_location("package_meomeo_quickstep_contract", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class QuickstepProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-quickstep-contract-")
        self.root = Path(self.temp.name)
        self.source_inventory = self.root / "meomeoplayer-source.sha256"
        required = {
            **self.module.GUEST_SOURCE_TREE_PATHS,
            **self.module.GUEST_SOURCE_FILE_PATHS,
        }
        rows = [
            f"{role} {'a' * 64}  {suffix}\n"
            for role, suffix in required.items()
        ]
        rows.extend(
            [
                "navigation " + "b" * 64 + "  /srv/meomeoplayer/source/GuestOS/navigation\n",
                "quickstep-navigation-patch-script "
                + self.module.QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/navigation/apply-quickstep-hidden-navigation.py\n",
                "quickstep-navigation-patch "
                + self.module.QUICKSTEP_NAVIGATION_PATCH_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/navigation/quickstep-hidden-navigation.patch\n",
                "quickstep-navigation-patch-report "
                + "e" * 64
                + "  /srv/meomeoplayer/source/.meomeoplayer-quickstep-hidden-navigation-patch.json\n",
                "quickstep-navigation-patch-report-export "
                + "f" * 64
                + "  /srv/meomeoplayer/out/meomeoplayer-quickstep-hidden-navigation-patch.json\n",
            ]
        )
        self.source_inventory.write_text("".join(rows), encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _valid_receipt_payload(self) -> dict[str, object]:
        return {
            "aosp_tag": self.module.AOSP_TAG,
            "patch": {
                "path": self.module.QUICKSTEP_NAVIGATION_PATCH_RELATIVE,
                "sha256": self.module.QUICKSTEP_NAVIGATION_PATCH_SHA256,
            },
            "runtime_verified": False,
            "schema": self.module.QUICKSTEP_NAVIGATION_PATCH_RECEIPT_SCHEMA,
            "source_after_sha256": self.module.QUICKSTEP_NAVIGATION_SOURCE_AFTER_SHA256,
            "source_before_sha256": self.module.QUICKSTEP_NAVIGATION_SOURCE_BEFORE_SHA256,
            "source_blob_sha1": self.module.QUICKSTEP_NAVIGATION_SOURCE_BLOB_SHA1,
            "source_file": self.module.QUICKSTEP_NAVIGATION_SOURCE_FILE,
            "source_project": self.module.QUICKSTEP_NAVIGATION_SOURCE_PROJECT,
            "source_project_revision": self.module.QUICKSTEP_NAVIGATION_SOURCE_PROJECT_REVISION,
            "source_project_tag_object": self.module.QUICKSTEP_NAVIGATION_SOURCE_PROJECT_TAG_OBJECT,
            "status": "applied",
        }

    def _validation_inputs(
        self,
        payload: dict[str, object],
        *,
        patch_hash: str | None = None,
        script_hash: str | None = None,
    ) -> tuple[Path, dict[str, str], dict[str, str], dict[str, str]]:
        """Create internally consistent receipt/inventory bindings for one case."""
        if patch_hash is not None:
            patch = payload["patch"]
            assert isinstance(patch, dict)
            patch["sha256"] = patch_hash
        receipt = self.root / self.module.QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        records["quickstep-navigation-patch-report-export"] = receipt_sha
        records["quickstep-navigation-patch-report"] = "e" * 64
        if patch_hash is not None:
            records["quickstep-navigation-patch"] = patch_hash
        if script_hash is not None:
            records["quickstep-navigation-patch-script"] = script_hash
        guest_fields = {
            "quickstep_navigation_patch_script_sha256": records[
                "quickstep-navigation-patch-script"
            ],
            "quickstep_navigation_patch_sha256": records[
                "quickstep-navigation-patch"
            ],
            "quickstep_navigation_patch_report_sha256": records[
                "quickstep-navigation-patch-report"
            ],
            "quickstep_navigation_patch_report_export_sha256": receipt_sha,
        }
        artifacts = {self.module.QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME: receipt_sha}
        return receipt, records, artifacts, guest_fields

    def test_accepts_full_quickstep_source_inventory_and_keeps_rows(self) -> None:
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        self.assertEqual(records["navigation"], "b" * 64)
        self.assertEqual(
            records["quickstep-navigation-patch"],
            self.module.QUICKSTEP_NAVIGATION_PATCH_SHA256,
        )
        self.assertEqual(
            records["quickstep-navigation-patch-script"],
            self.module.QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256,
        )
        self.assertEqual(
            records["quickstep-navigation-patch-report-export"],
            "f" * 64,
        )

    def test_rejects_unknown_role_even_when_quickstep_rows_are_valid(self) -> None:
        self.source_inventory.write_text(
            self.source_inventory.read_text(encoding="utf-8")
            + "quickstep-navigation-patch-typo "
            + "1" * 64
            + "  /srv/meomeoplayer/source/GuestOS/navigation/quickstep-hidden-navigation.patch\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(self.module.PackagingError, "guest source hashes has an invalid line"):
            self.module.parse_guest_source_inventory(self.source_inventory)

    def test_rejects_partial_quickstep_source_record_set(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = source.replace(
            "quickstep-navigation-patch-report-export "
            + "f" * 64
            + "  /srv/meomeoplayer/out/meomeoplayer-quickstep-hidden-navigation-patch.json\n",
            "",
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(self.module.PackagingError, "Quickstep navigation records must be complete"):
            self.module.parse_guest_source_inventory(self.source_inventory)

    def test_validates_receipt_against_source_and_artifact_inventories(self) -> None:
        receipt, records, artifacts, guest_fields = self._validation_inputs(
            self._valid_receipt_payload()
        )
        validated = self.module.validate_quickstep_navigation_patch_receipt(
            receipt,
            records,
            artifacts,
            guest_fields,
        )
        self.assertEqual(validated["status"], "applied")

    def test_rejects_self_consistent_modified_patch_and_script(self) -> None:
        cases = (
            (
                "patch",
                {"patch_hash": "1" * 64},
                "reviewed Quickstep source",
            ),
            (
                "helper",
                {"script_hash": "2" * 64},
                "reviewed Quickstep source",
            ),
        )
        for name, overrides, message in cases:
            with self.subTest(name=name):
                receipt, records, artifacts, guest_fields = self._validation_inputs(
                    self._valid_receipt_payload(),
                    **overrides,
                )
                with self.assertRaisesRegex(self.module.PackagingError, message):
                    self.module.validate_quickstep_navigation_patch_receipt(
                        receipt,
                        records,
                        artifacts,
                        guest_fields,
                    )

    def test_rejects_unreviewed_receipt_metadata(self) -> None:
        cases = (
            (
                "source_project_revision",
                "0" * 40,
                "source project revision",
            ),
            (
                "source_project_tag_object",
                "0" * 40,
                "source project tag object",
            ),
            ("source_blob_sha1", "0" * 40, "source blob"),
            (
                "source_before_sha256",
                "0" * 64,
                "source_before_sha256",
            ),
            (
                "source_after_sha256",
                "0" * 64,
                "source_after_sha256",
            ),
            ("runtime_verified", True, "runtime_verified"),
        )
        for field, value, message in cases:
            with self.subTest(field=field):
                payload = self._valid_receipt_payload()
                payload[field] = value
                receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
                with self.assertRaisesRegex(self.module.PackagingError, message):
                    self.module.validate_quickstep_navigation_patch_receipt(
                        receipt,
                        records,
                        artifacts,
                        guest_fields,
                    )

    def test_wrapper_keeps_navigation_tree_hash_with_quickstep_sources(self) -> None:
        destination = self.root / "managed-guest-provenance.json"
        image_inputs = {
            role: (Path(filename), "a" * 64, "aosp-emulator-export")
            for role, filename in (
                ("kernel", "kernel-ranchu"),
                ("ramdisk", "ramdisk.img"),
                ("system", "system.img"),
                ("vendor", "vendor.img"),
                ("userdata", "userdata.img"),
            )
        }
        boot_inputs = {
            "data": (Path("data"), "b" * 64, "aosp-emulator-export", None),
        }
        quickstep_hashes = {
            "navigation": "c" * 64,
            "quickstep-navigation-patch-script": self.module.QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256,
            "quickstep-navigation-patch": self.module.QUICKSTEP_NAVIGATION_PATCH_SHA256,
            "quickstep-navigation-patch-report": "d" * 64,
            "quickstep-navigation-patch-report-export": "e" * 64,
        }
        self.module.write_guest_wrapper(
            destination,
            "provenance/guest/aosp-build-provenance.txt",
            "1" * 64,
            "provenance/guest/aosp-manifest.lock.xml",
            "2" * 64,
            "provenance/guest/aosp-source.sha256",
            "3" * 64,
            "provenance/guest/aosp-artifacts.sha256",
            "4" * 64,
            image_inputs,
            boot_inputs,
            None,
            None,
            "provenance/guest/meomeoplayer-app-resources.json",
            "5" * 64,
            None,
            None,
            "provenance/guest/meomeoplayer-safety-center-patch.json",
            "6" * 64,
            {},
            "provenance/guest/meomeoplayer-quickstep-hidden-navigation-patch.json",
            "7" * 64,
            quickstep_hashes,
            {},
            None,
            False,
        )
        wrapper = json.loads(destination.read_text(encoding="utf-8"))
        self.assertEqual(
            wrapper["quickstep_navigation_patch"]["source_hashes"]["navigation"],
            "c" * 64,
        )


if __name__ == "__main__":
    unittest.main()
