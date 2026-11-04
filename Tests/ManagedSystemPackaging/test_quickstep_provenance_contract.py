#!/usr/bin/env python3
"""Focused tests for the Android 16 Quickstep export contract."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import copy
import subprocess
import sys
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
    def testModernRecentsHelperMatchesBuildAndPackagingPins(self) -> None:
        module = load_packager()
        helper = REPO / module.QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_RELATIVE
        digest = hashlib.sha256(helper.read_bytes()).hexdigest()
        self.assertEqual(digest, module.QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256)
        builder = (REPO / "Scripts/build-android-guest.sh").read_text()
        self.assertIn(
            f'QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_EXPECTED_SHA256="{digest}"',
            builder,
        )

    def testLinuxBuilderAcceptsReviewedRecentsReceiptAndRejectsWrongListShape(self) -> None:
        builder = (REPO / "Scripts/build-android-guest.sh").read_text()
        marker = 'QUICKSTEP_MODERN_RECENTS_PATCH_INFO="$(python3 - "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" <<\'PY\'\n'
        program = builder.split(marker, 1)[1].split("\nPY\n", 1)[0]
        payload = {
            "schema": "meomeoplayer.quickstep-modern-recents-patch.v2",
            "status": "applied", "aosp_tag": "android-16.0.0_r4",
            "source_project": "packages/apps/Launcher3",
            "source_project_revision": "bbd0e27be08cf2f957b62f5af95669b3203b92a0",
            "source_project_tag_object": "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e",
            "patch": {"path": "GuestOS/navigation/quickstep-modern-recents.patch", "sha256": self.module.QUICKSTEP_MODERN_RECENTS_PATCH_SHA256},
            "shared_ui_sources": list(self.module.QUICKSTEP_MODERN_RECENTS_SHARED_UI_SOURCES),
            "source_files": [
                {
                    "path": item["path"],
                    "status": "patched",
                    "blob_sha1": item["blob_sha1"],
                    "before_sha256": item["before_sha256"],
                    "after_sha256": item["after_sha256"],
                    "v12_after_sha256": item["v12_after_sha256"],
                }
                for item in self.module.QUICKSTEP_MODERN_RECENTS_SOURCE_FILES
            ],
            "scope": dict(self.module.QUICKSTEP_MODERN_RECENTS_SCOPE),
            "v12_legacy_patch": {
                "path": self.module.QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_RELATIVE,
                "sha256": self.module.QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256,
                "reverse_applied_before_current_patch": True,
            },
            "runtime_verified": False,
        }
        receipt = self.root / "linux-recents-receipt.json"
        receipt.write_text(json.dumps(payload))
        accepted = subprocess.run([sys.executable, "-c", program, str(receipt)], capture_output=True, text=True)
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        for malformed in [{}, [{} for _ in range(9)], None]:
            payload["source_files"] = malformed
            receipt.write_text(json.dumps(payload))
            rejected = subprocess.run([sys.executable, "-c", program, str(receipt)], capture_output=True, text=True)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn("ten source files", rejected.stderr)

    def _valid_modern_recents_payload(self) -> dict[str, object]:
        return {
            "schema": self.module.QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_SCHEMA,
            "status": "already_applied",
            "aosp_tag": self.module.AOSP_TAG,
            "source_project": self.module.QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT,
            "source_project_revision": self.module.QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_REVISION,
            "source_project_tag_object": self.module.QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_TAG_OBJECT,
            "patch": {
                "path": self.module.QUICKSTEP_MODERN_RECENTS_PATCH_RELATIVE,
                "sha256": self.module.QUICKSTEP_MODERN_RECENTS_PATCH_SHA256,
            },
            "shared_ui_sources": list(self.module.QUICKSTEP_MODERN_RECENTS_SHARED_UI_SOURCES),
            "scope": dict(self.module.QUICKSTEP_MODERN_RECENTS_SCOPE),
            "v12_legacy_patch": {
                "path": self.module.QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_RELATIVE,
                "sha256": self.module.QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256,
                "reverse_applied_before_current_patch": True,
            },
            "source_files": [
                {
                    "path": item["path"],
                    "status": "patched",
                    "blob_sha1": item["blob_sha1"],
                    "before_sha256": item["before_sha256"],
                    "after_sha256": item["after_sha256"],
                    "v12_after_sha256": item["v12_after_sha256"],
                }
                for item in self.module.QUICKSTEP_MODERN_RECENTS_SOURCE_FILES
            ],
            "runtime_verified": False,
        }

    def _modern_recents_validation_inputs(
        self, payload: dict[str, object]
    ) -> tuple[Path, dict[str, str], dict[str, str], dict[str, str]]:
        receipt = self.root / self.module.QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        report_sha = "e" * 64
        records = {
            "quickstep-modern-recents-patch-script": self.module.QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256,
            "quickstep-modern-recents-patch": self.module.QUICKSTEP_MODERN_RECENTS_PATCH_SHA256,
            "quickstep-modern-recents-v12-legacy-patch": self.module.QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256,
            "quickstep-modern-recents-patch-report": report_sha,
            "quickstep-modern-recents-patch-report-export": receipt_sha,
        }
        artifacts = {
            self.module.QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME: receipt_sha
        }
        guest_fields = {
            "quickstep_modern_recents_patch_script_sha256": self.module.QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256,
            "quickstep_modern_recents_patch_sha256": self.module.QUICKSTEP_MODERN_RECENTS_PATCH_SHA256,
            "quickstep_modern_recents_v12_legacy_patch_sha256": self.module.QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256,
            "quickstep_modern_recents_patch_status": "already_applied",
            "quickstep_modern_recents_source_revision": self.module.QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_REVISION,
            "quickstep_modern_recents_patch_report_sha256": report_sha,
            "quickstep_modern_recents_patch_report_export_sha256": receipt_sha,
            "quickstep_modern_recents_runtime_verified": "false",
        }
        return receipt, records, artifacts, guest_fields

    def test_packager_accepts_repeat_receipt_with_patched_source_rows(self) -> None:
        receipt, records, artifacts, guest_fields = self._modern_recents_validation_inputs(
            self._valid_modern_recents_payload()
        )
        validated = self.module.validate_quickstep_modern_recents_patch_receipt(
            receipt,
            records,
            artifacts,
            guest_fields,
        )
        self.assertEqual(validated["status"], "already_applied")
        self.assertTrue(all(row["status"] == "patched" for row in validated["source_files"]))

    def test_packager_rejects_mixed_unknown_or_changed_modern_recents_rows(self) -> None:
        cases = (
            ("mixed", {"status": "base"}, "source_files"),
            ("unknown", {"status": "unrecognized"}, "source_files"),
            ("hash", {"after_sha256": "f" * 64}, "source_files"),
        )
        for name, mutation, message in cases:
            with self.subTest(name=name):
                payload = self._valid_modern_recents_payload()
                rows = payload["source_files"]
                assert isinstance(rows, list)
                rows[0] = {**rows[0], **mutation}
                receipt, records, artifacts, guest_fields = self._modern_recents_validation_inputs(payload)
                with self.assertRaisesRegex(self.module.PackagingError, message):
                    self.module.validate_quickstep_modern_recents_patch_receipt(
                        receipt,
                        records,
                        artifacts,
                        guest_fields,
                    )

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
        records["quickstep-navigation-patch-report"] = receipt_sha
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
        systemui_hashes = {
            "systemui-compact-qs-patch": self.module.SYSTEMUI_COMPACT_QS_PATCH_SHA256,
            "systemui-compact-qs-v18-patch": self.module.SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256,
            "systemui-compact-qs-v19-patch": self.module.SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256,
            "systemui-compact-qs-patch-script": self.module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256,
            "systemui-compact-qs-provenance": self.module.SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256,
            "systemui-compact-qs-patch-report": "f" * 64,
            "systemui-compact-qs-patch-report-export": "g" * 64,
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
            "provenance/guest/meomeoplayer-systemui-compact-qs-patch.json",
            "8" * 64,
            systemui_hashes,
            {},
            None,
            False,
        )
        wrapper = json.loads(destination.read_text(encoding="utf-8"))
        self.assertEqual(
            wrapper["quickstep_navigation_patch"]["source_hashes"]["navigation"],
            "c" * 64,
        )
        self.assertEqual(
            wrapper["systemui_compact_qs_patch"]["source_hashes"][
                "systemui-compact-qs-patch-script"
            ],
            self.module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256,
        )
        self.assertEqual(
            wrapper["systemui_compact_qs_patch"]["source_hashes"][
                "systemui-compact-qs-provenance"
            ],
            self.module.SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256,
        )
        self.assertEqual(
            wrapper["systemui_compact_qs_patch"]["source_hashes"][
                "systemui-compact-qs-v19-patch"
            ],
            self.module.SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256,
        )


class QuickstepConfigPreloadReadinessProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(
            prefix="meomeo-quickstep-config-preload-contract-"
        )
        self.root = Path(self.temp.name)
        self.source_inventory = self.root / "meomeoplayer-source.sha256"
        self.hidden_receipt = (
            self.root / self.module.QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME
        )
        self.hidden_payload = {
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
            "status": "already_applied",
        }
        self.hidden_receipt.write_text(
            json.dumps(self.hidden_payload, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        self.hidden_receipt_sha = hashlib.sha256(
            self.hidden_receipt.read_bytes()
        ).hexdigest()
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
                "navigation "
                + "b" * 64
                + "  /srv/meomeoplayer/source/GuestOS/navigation\n",
                "quickstep-navigation-patch-script "
                + self.module.QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/navigation/apply-quickstep-hidden-navigation.py\n",
                "quickstep-navigation-patch "
                + self.module.QUICKSTEP_NAVIGATION_PATCH_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/navigation/quickstep-hidden-navigation.patch\n",
                "quickstep-navigation-patch-report "
                + self.hidden_receipt_sha
                + "  /srv/meomeoplayer/source/.meomeoplayer-quickstep-hidden-navigation-patch.json\n",
                "quickstep-navigation-patch-report-export "
                + self.hidden_receipt_sha
                + "  /srv/meomeoplayer/out/meomeoplayer-quickstep-hidden-navigation-patch.json\n",
                "quickstep-config-preload-readiness-patch-script "
                + self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/navigation/apply-quickstep-config-preload-readiness.py\n",
                "quickstep-config-preload-readiness-patch "
                + self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/navigation/quickstep-config-preload-readiness.patch\n",
                "quickstep-config-preload-readiness-provenance "
                + self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/navigation/quickstep-config-preload-readiness.provenance.json\n",
                "quickstep-config-preload-readiness-patch-report "
                + "e" * 64
                + "  /srv/meomeoplayer/source/.meomeoplayer-quickstep-config-preload-readiness-patch.json\n",
                "quickstep-config-preload-readiness-patch-report-export "
                + "f" * 64
                + "  /srv/meomeoplayer/out/meomeoplayer-quickstep-config-preload-readiness-patch.json\n",
            ]
        )
        self.source_inventory.write_text("".join(rows), encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_config_preload_helper_and_provenance_match_packager_pins(self) -> None:
        helper_path = REPO / self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_RELATIVE
        helper_digest = hashlib.sha256(helper_path.read_bytes()).hexdigest()
        self.assertEqual(
            helper_digest,
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256,
        )
        patch_path = REPO / self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RELATIVE
        self.assertEqual(
            hashlib.sha256(patch_path.read_bytes()).hexdigest(),
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256,
        )
        provenance_path = REPO / self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_RELATIVE
        self.assertEqual(
            hashlib.sha256(provenance_path.read_bytes()).hexdigest(),
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256,
        )
        provenance = json.loads(provenance_path.read_text(encoding="utf-8"))
        self.assertEqual(
            provenance["schema"],
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SCHEMA,
        )
        self.assertEqual(
            provenance["patch"],
            {
                "path": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RELATIVE,
                "sha256": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256,
            },
        )
        self.assertEqual(
            provenance["source_after_sha256"],
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_AFTER_SHA256,
        )
        self.assertEqual(
            provenance["source_file"],
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_FILE,
        )
        self.assertEqual(
            provenance["source_files"],
            list(self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_FILES),
        )
        self.assertEqual(
            provenance["source_files"][-1],
            {
                "path": (
                    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/"
                    "AbsSwipeUpHandler.java"
                ),
                "blob_sha1": "cac4a95ded0bf599c855f45a09e8015be00a4d52",
                "before_sha256": (
                    "353ae952f6d1e90413cffc48cb4a1fe1794a593e8fd82891f8b1694ed5bfb44c"
                ),
                "after_sha256": (
                    "34fe9ee871460feb46f941b420666a464d7554956e5b31d1b8336dd24b6a7187"
                ),
            },
        )
        self.assertEqual(
            provenance["existing_lifecycle_path"],
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SCOPE["existing_lifecycle_path"],
        )
        self.assertEqual(
            provenance["config_change_preload"]["replacement_started_event"],
            "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)",
        )
        self.assertTrue(
            provenance["config_change_preload"][
                "replacement_container_started_required"
            ]
        )
        self.assertTrue(
            provenance["config_change_preload"][
                "configuration_recreation_preserves_animation_handler"
            ]
        )
        self.assertTrue(
            provenance["config_change_preload"][
                "ordinary_destroy_invalidates_animation_handler"
            ]
        )
        self.assertEqual(
            provenance["readiness_gate"]["replacement_started_event"],
            "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)",
        )
        helper_spec = importlib.util.spec_from_file_location(
            "quickstep_config_preload_readiness_packager_contract", helper_path
        )
        if helper_spec is None or helper_spec.loader is None:
            raise RuntimeError(f"could not load config preload helper: {helper_path}")
        helper = importlib.util.module_from_spec(helper_spec)
        helper_spec.loader.exec_module(helper)
        self.assertEqual(provenance, helper.expected_provenance())
        helper_receipt = helper.make_record(
            "already_applied",
            helper.LAUNCHER_PROJECT_REVISION,
            self.hidden_receipt,
            self.hidden_payload,
        )
        self.assertEqual(
            set(helper_receipt),
            {
                "aosp_tag",
                "composition",
                "patch",
                "previous_receipt",
                "provenance",
                "runtime_verified",
                "schema",
                "scope",
                "source_after_sha256",
                "source_before_sha256",
                "source_blob_sha1",
                "source_file",
                "source_files",
                "source_project",
                "source_project_revision",
                "source_project_tag_object",
                "status",
            },
        )
        self.assertEqual(
            helper_receipt["schema"],
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_SCHEMA,
        )
        self.assertEqual(
            helper_receipt["scope"], self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SCOPE
        )
        self.assertEqual(
            helper_receipt["composition"],
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_COMPOSITION,
        )
        self.assertEqual(
            set(helper_receipt["previous_receipt"]),
            {"schema", "status", "source_after_sha256", "sha256"},
        )
        self.assertEqual(
            helper_receipt["previous_receipt"],
            {
                "schema": self.module.QUICKSTEP_NAVIGATION_PATCH_RECEIPT_SCHEMA,
                "status": self.hidden_payload["status"],
                "source_after_sha256": self.module.QUICKSTEP_NAVIGATION_SOURCE_AFTER_SHA256,
                "sha256": self.hidden_receipt_sha,
            },
        )
        self.assertEqual(
            helper_receipt["provenance"],
            {
                "path": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_RELATIVE,
                "sha256": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256,
            },
        )

    def test_linux_builder_invokes_exports_and_records_config_preload_contract(self) -> None:
        builder = (REPO / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        self.assertIn(
            f'QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPECTED_SHA256="{self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256}"',
            builder,
        )
        self.assertIn(
            f'QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_EXPECTED_SHA256="{self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256}"',
            builder,
        )
        self.assertIn(
            f'QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_EXPECTED_SHA256="{self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256}"',
            builder,
        )
        self.assertIn(
            'python3 "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT" \\\n    --aosp-root "$PWD" \\\n    --patch "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH" \\\n    --report "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" \\\n    --previous-report "$QUICKSTEP_NAVIGATION_PATCH_REPORT"',
            builder,
        )
        self.assertIn(
            "meomeoplayer.quickstep-config-preload-readiness-patch.v8", builder
        )
        self.assertIn(
            "QUICKSTEP_CONFIG_PRELOAD_READINESS_COMBINED_SOURCE_AFTER_SHA256",
            builder,
        )
        self.assertIn(
            'QUICKSTEP_CONFIG_PRELOAD_READINESS_V4_SOURCE_AFTER_SHA256="61efe3e8054d455bfbdba571d9b29eb418bcb6f822710874ba054d08b2bb9113"',
            builder,
        )
        self.assertIn(
            "reusing the verified Quickstep hidden-navigation receipt for the v8 combined source",
            builder,
        )
        self.assertIn(
            'QUICKSTEP_CONFIG_PRELOAD_READINESS_V7_SOURCE_AFTER_SHA256="3aa94d94990c4a968869ea9e88324a2db293cd30a473af7fc44ce6bf9a3fd67a"',
            builder,
        )
        self.assertIn(
            "reusing the verified Quickstep hidden-navigation receipt for the reviewed v7 source",
            builder,
        )
        self.assertIn(
            'QUICKSTEP_CONFIG_PRELOAD_READINESS_V5_SOURCE_AFTER_SHA256="ae2e269e39d109ee12b0d9ad74d9b22a4d5dc6607aa2bcea8bb8abc45e476f0a"',
            builder,
        )
        self.assertIn(
            "reusing the verified Quickstep hidden-navigation receipt for the reviewed v5 source",
            builder,
        )
        self.assertIn(
            "reusing the verified Quickstep hidden-navigation receipt for the reviewed v4 source",
            builder,
        )
        self.assertIn(
            'elif [[ "$QUICKSTEP_TIS_SOURCE_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_V4_SOURCE_AFTER_SHA256" ]]; then',
            builder,
        )
        self.assertIn(
            'reviewed V4 Quickstep source requires an existing hidden-navigation receipt',
            builder,
        )
        self.assertIn(
            "meomeoplayer.quickstep-hidden-navigation-patch.v1", builder
        )
        self.assertIn('"required_previous_source_sha256"', builder)
        self.assertIn('"composition"', builder)
        self.assertIn('"combined_source_after_sha256"', builder)
        self.assertIn('"previous_receipt"', builder)
        self.assertIn("hashlib.sha256(previous_path.read_bytes()).hexdigest()", builder)
        self.assertIn(
            "required Quickstep hidden-navigation patch receipt source postimage changed",
            builder,
        )
        self.assertIn(
            "meomeoplayer-quickstep-config-preload-readiness-patch.json \\",
            builder,
        )
        self.assertNotIn(r'QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT="\${PWD}', builder)
        inventory_rows = {
            "quickstep-config-preload-readiness-patch": 'printf \'quickstep-config-preload-readiness-patch %s  %s\\n\' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH"',
            "quickstep-config-preload-readiness-patch-script": 'printf \'quickstep-config-preload-readiness-patch-script %s  %s\\n\' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT"',
            "quickstep-config-preload-readiness-provenance": 'printf \'quickstep-config-preload-readiness-provenance %s  %s\\n\' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE"',
            "quickstep-config-preload-readiness-patch-report": 'printf \'quickstep-config-preload-readiness-patch-report %s  %s\\n\' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT"',
            "quickstep-config-preload-readiness-patch-report-export": 'printf \'quickstep-config-preload-readiness-patch-report-export %s  %s\\n\' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT"',
        }
        self.assertEqual(
            set(inventory_rows),
            set(self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_ROLES),
        )
        for row in inventory_rows.values():
            self.assertIn(row, builder)
        for field in (
            "quickstep_config_preload_readiness_patch_script",
            "quickstep_config_preload_readiness_patch",
            "quickstep_config_preload_readiness_provenance",
            "quickstep_config_preload_readiness_patch_status",
            "quickstep_config_preload_readiness_source_revision",
            "quickstep_config_preload_readiness_patch_report",
            "quickstep_config_preload_readiness_patch_report_export",
            "quickstep_config_preload_readiness_runtime_verified=false",
        ):
            self.assertIn(field, builder)
        self.assertIn(
            'QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT="$PRODUCT_OUT/$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_NAME"',
            builder,
        )
        self.assertIn(
            '[[ "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_SHA256" ]]',
            builder,
        )

    def test_linux_builder_validator_accepts_actual_helper_output_and_rejects_unbound_predecessor(self) -> None:
        builder = (REPO / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        marker = (
            'QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_INFO="$(python3 - '
            '"$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" '
            '"$QUICKSTEP_NAVIGATION_PATCH_REPORT" <<\'PY\'\n'
        )
        program = builder.split(marker, 1)[1].split("\nPY\n", 1)[0]
        helper_path = REPO / self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_RELATIVE
        helper_spec = importlib.util.spec_from_file_location(
            "quickstep_config_preload_readiness_builder_fixture", helper_path
        )
        if helper_spec is None or helper_spec.loader is None:
            raise RuntimeError(f"could not load config preload helper: {helper_path}")
        helper = importlib.util.module_from_spec(helper_spec)
        helper_spec.loader.exec_module(helper)
        payload = helper.make_record(
            "already_applied",
            helper.LAUNCHER_PROJECT_REVISION,
            self.hidden_receipt,
            self.hidden_payload,
        )
        receipt = self.root / self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        accepted = subprocess.run(
            [sys.executable, "-c", program, str(receipt), str(self.hidden_receipt)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        payload["previous_receipt"]["sha256"] = "0" * 64
        receipt.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        rejected = subprocess.run(
            [sys.executable, "-c", program, str(receipt), str(self.hidden_receipt)],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("previous_receipt", rejected.stderr)

    def _valid_receipt_payload(self) -> dict[str, object]:
        helper_path = REPO / self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_RELATIVE
        helper_spec = importlib.util.spec_from_file_location(
            "quickstep_config_preload_readiness_validation_fixture", helper_path
        )
        if helper_spec is None or helper_spec.loader is None:
            raise RuntimeError(f"could not load config preload helper: {helper_path}")
        helper = importlib.util.module_from_spec(helper_spec)
        helper_spec.loader.exec_module(helper)
        return helper.make_record(
            "already_applied",
            helper.LAUNCHER_PROJECT_REVISION,
            self.hidden_receipt,
            self.hidden_payload,
        )

    def _validation_inputs(
        self,
        payload: dict[str, object],
    ) -> tuple[Path, dict[str, str], dict[str, str], dict[str, str]]:
        receipt = self.root / self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        records["quickstep-navigation-patch-report"] = self.hidden_receipt_sha
        records["quickstep-navigation-patch-report-export"] = self.hidden_receipt_sha
        records["quickstep-config-preload-readiness-patch-report"] = "e" * 64
        records["quickstep-config-preload-readiness-patch-report-export"] = receipt_sha
        guest_fields = {
            "quickstep_navigation_patch_script": "/srv/meomeoplayer/source/GuestOS/navigation/apply-quickstep-hidden-navigation.py",
            "quickstep_navigation_patch_script_sha256": self.module.QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256,
            "quickstep_navigation_patch": "/srv/meomeoplayer/source/GuestOS/navigation/quickstep-hidden-navigation.patch",
            "quickstep_navigation_patch_sha256": self.module.QUICKSTEP_NAVIGATION_PATCH_SHA256,
            "quickstep_navigation_patch_report": "/srv/meomeoplayer/source/.meomeoplayer-quickstep-hidden-navigation-patch.json",
            "quickstep_navigation_patch_report_sha256": self.hidden_receipt_sha,
            "quickstep_navigation_patch_report_export": "/srv/meomeoplayer/out/meomeoplayer-quickstep-hidden-navigation-patch.json",
            "quickstep_navigation_patch_report_export_sha256": self.hidden_receipt_sha,
            "quickstep_config_preload_readiness_patch_script": "/srv/meomeoplayer/source/GuestOS/navigation/apply-quickstep-config-preload-readiness.py",
            "quickstep_config_preload_readiness_patch_script_sha256": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256,
            "quickstep_config_preload_readiness_patch": "/srv/meomeoplayer/source/GuestOS/navigation/quickstep-config-preload-readiness.patch",
            "quickstep_config_preload_readiness_patch_sha256": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256,
            "quickstep_config_preload_readiness_provenance": "/srv/meomeoplayer/source/GuestOS/navigation/quickstep-config-preload-readiness.provenance.json",
            "quickstep_config_preload_readiness_provenance_sha256": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256,
            "quickstep_config_preload_readiness_patch_status": "already_applied",
            "quickstep_config_preload_readiness_source_revision": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT_REVISION,
            "quickstep_config_preload_readiness_patch_report": "/srv/meomeoplayer/source/.meomeoplayer-quickstep-config-preload-readiness-patch.json",
            "quickstep_config_preload_readiness_patch_report_sha256": "e" * 64,
            "quickstep_config_preload_readiness_patch_report_export": "/srv/meomeoplayer/out/meomeoplayer-quickstep-config-preload-readiness-patch.json",
            "quickstep_config_preload_readiness_patch_report_export_sha256": receipt_sha,
            "quickstep_config_preload_readiness_runtime_verified": "false",
        }
        artifacts = {
            self.module.QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME: self.hidden_receipt_sha,
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME: receipt_sha
        }
        return receipt, records, artifacts, guest_fields

    def test_accepts_complete_config_preload_readiness_contract(self) -> None:
        receipt, records, artifacts, guest_fields = self._validation_inputs(
            self._valid_receipt_payload()
        )
        validated = self.module.validate_quickstep_config_preload_readiness_patch_receipt(
            receipt,
            records,
            artifacts,
            guest_fields,
            self.hidden_receipt,
        )
        self.assertEqual(validated["status"], "already_applied")
        self.assertEqual(
            validated["source_before_sha256"],
            self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_BEFORE_SHA256,
        )

    def test_rejects_legacy_v7_receipt_as_current_contract(self) -> None:
        payload = self._valid_receipt_payload()
        payload["schema"] = "meomeoplayer.quickstep-config-preload-readiness-patch.v7"
        receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "unsupported schema",
        ):
            self.module.validate_quickstep_config_preload_readiness_patch_receipt(
                receipt,
                records,
                artifacts,
                guest_fields,
                self.hidden_receipt,
            )

    def test_source_inventory_requires_all_five_config_preload_roles(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = "".join(
            line
            for line in source.splitlines(keepends=True)
            if not line.startswith("quickstep-config-preload-readiness-provenance ")
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "Quickstep config preload readiness records must be complete",
        ):
            self.module.parse_guest_source_inventory(self.source_inventory)

    def test_rejects_self_consistent_modified_patch_helper_or_provenance(self) -> None:
        cases = (
            (
                "patch",
                "quickstep-config-preload-readiness-patch",
                "1" * 64,
                "reviewed Quickstep config preload readiness source",
            ),
            (
                "helper",
                "quickstep-config-preload-readiness-patch-script",
                "2" * 64,
                "reviewed Quickstep config preload readiness source",
            ),
            (
                "provenance",
                "quickstep-config-preload-readiness-provenance",
                "3" * 64,
                "reviewed Quickstep config preload readiness source",
            ),
        )
        for name, role, digest, message in cases:
            with self.subTest(name=name):
                payload = self._valid_receipt_payload()
                receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
                records[role] = digest
                with self.assertRaisesRegex(self.module.PackagingError, message):
                    self.module.validate_quickstep_config_preload_readiness_patch_receipt(
                        receipt,
                        records,
                        artifacts,
                        guest_fields,
                        self.hidden_receipt,
                    )

    def test_rejects_source_preimage_composition_or_scope_drift(self) -> None:
        cases = (
            (
                "source_before_sha256",
                "0" * 64,
                "source_before_sha256",
            ),
            (
                "scope",
                {"activity": "other"},
                "scope",
            ),
            (
                "composition",
                {
                    **self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_COMPOSITION,
                    "combined_source_after_sha256": "0" * 64,
                },
                "composition",
            ),
            (
                "provenance",
                {
                    "path": self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_RELATIVE,
                    "sha256": "0" * 64,
                },
                "provenance record",
            ),
        )
        for field, value, message in cases:
            with self.subTest(field=field):
                payload = self._valid_receipt_payload()
                payload[field] = value
                receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
                with self.assertRaisesRegex(self.module.PackagingError, message):
                    self.module.validate_quickstep_config_preload_readiness_patch_receipt(
                        receipt,
                        records,
                        artifacts,
                        guest_fields,
                        self.hidden_receipt,
                    )

    def test_rejects_missing_or_unbound_actual_previous_receipt(self) -> None:
        payload = self._valid_receipt_payload()
        payload.pop("previous_receipt")
        receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "Quickstep config preload readiness patch receipt has unexpected fields",
        ):
            self.module.validate_quickstep_config_preload_readiness_patch_receipt(
                receipt,
                records,
                artifacts,
                guest_fields,
                self.hidden_receipt,
            )

        payload = self._valid_receipt_payload()
        previous = payload["previous_receipt"]
        assert isinstance(previous, dict)
        previous["sha256"] = "0" * 64
        receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
        with self.assertRaisesRegex(
            self.module.PackagingError, "previous_receipt does not match"
        ):
            self.module.validate_quickstep_config_preload_readiness_patch_receipt(
                receipt,
                records,
                artifacts,
                guest_fields,
                self.hidden_receipt,
            )

        payload = self._valid_receipt_payload()
        receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
        tampered = dict(self.hidden_payload)
        tampered["source_after_sha256"] = "0" * 64
        self.hidden_receipt.write_text(
            json.dumps(tampered, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(
            self.module.PackagingError, "receipt export SHA-256 mismatch"
        ):
            self.module.validate_quickstep_config_preload_readiness_patch_receipt(
                receipt,
                records,
                artifacts,
                guest_fields,
                self.hidden_receipt,
            )

    def test_wrapper_preserves_config_preload_source_hashes(self) -> None:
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
        boot_inputs = {"data": (Path("data"), "b" * 64, "aosp-emulator-export", None)}
        config_preload_hashes = {
            role: "c" * 64
            for role in self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_ROLES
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
            None,
            None,
            None,
            None,
            None,
            None,
            {},
            None,
            False,
            quickstep_config_preload_readiness_receipt_path=(
                "provenance/guest/"
                + self.module.QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME
            ),
            quickstep_config_preload_readiness_receipt_sha256="7" * 64,
            quickstep_config_preload_readiness_source_hashes=config_preload_hashes,
        )
        wrapper = json.loads(destination.read_text(encoding="utf-8"))
        self.assertEqual(
            wrapper["quickstep_config_preload_readiness_patch"]["source_hashes"],
            config_preload_hashes,
        )


class SystemUICompactQSProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-contract-")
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
                "systemui-compact-qs-patch "
                + self.module.SYSTEMUI_COMPACT_QS_PATCH_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch\n",
                "systemui-compact-qs-v18-patch "
                + self.module.SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v18.patch\n",
                "systemui-compact-qs-v19-patch "
                + self.module.SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v19.patch\n",
                "systemui-compact-qs-patch-script "
                + self.module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/apply-compact-qs-patch.py\n",
                "systemui-compact-qs-provenance "
                + self.module.SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs.json\n",
                "systemui-compact-qs-legacy-patch "
                + self.module.SYSTEMUI_COMPACT_QS_LEGACY_PATCH_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-legacy.patch\n",
                "systemui-compact-qs-alpha2-patch "
                + self.module.SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-alpha2.patch\n",
                "systemui-compact-qs-alpha2-provenance "
                + self.module.SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs-alpha2.json\n",
                "systemui-overlay-validator "
                + self.module.SYSTEMUI_OVERLAY_VALIDATOR_SHA256
                + "  /srv/meomeoplayer/source/GuestOS/systemui/validate-overlay.py\n",
                "systemui-compact-qs-patch-report "
                + "e" * 64
                + "  /srv/meomeoplayer/source/.meomeoplayer-systemui-compact-qs-patch.json\n",
                "systemui-compact-qs-patch-report-export "
                + "f" * 64
                + "  /srv/meomeoplayer/out/meomeoplayer-systemui-compact-qs-patch.json\n",
            ]
        )
        self.source_inventory.write_text("".join(rows), encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _load_worker_helper(self):
        helper_path = REPO / self.module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE
        spec = importlib.util.spec_from_file_location(
            "apply_compact_qs_patch_contract", helper_path
        )
        if spec is None or spec.loader is None:
            raise RuntimeError("could not load the SystemUI compact QS helper")
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        return helper

    def test_worker_helper_and_provenance_match_packager_contract(self) -> None:
        helper = self._load_worker_helper()
        self.assertEqual(
            helper.REPORT_SCHEMA,
            self.module.SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_SCHEMA,
        )
        self.assertEqual(
            helper.PATCH_SHA256,
            self.module.SYSTEMUI_COMPACT_QS_PATCH_SHA256,
        )
        worker_source_files = [
            {
                "path": str(helper.SYSTEMUI_PROJECT / relative),
                **values,
            }
            for relative, values in helper.SOURCE_FILES.items()
        ]
        self.assertEqual(
            worker_source_files,
            list(self.module.SYSTEMUI_COMPACT_QS_SOURCE_FILES),
        )
        self.assertEqual(
            helper.CURRENT_LAYOUT_CONTRACT,
            self.module.SYSTEMUI_COMPACT_QS_LAYOUT_CONTRACT,
        )
        self.assertEqual(
            helper.COMPOSITION_CONTRACT,
            self.module.SYSTEMUI_COMPACT_QS_COMPOSITION_CONTRACT,
        )
        self.assertEqual(
            helper.SOURCE_INVENTORY_ROLES,
            self.module.SYSTEMUI_COMPACT_QS_SOURCE_INVENTORY_ROLES,
        )

        provenance_path = REPO / self.module.SYSTEMUI_COMPACT_QS_PROVENANCE_RELATIVE
        provenance = json.loads(provenance_path.read_text(encoding="utf-8"))
        self.assertEqual(
            provenance["schema"], self.module.SYSTEMUI_COMPACT_QS_PROVENANCE_SCHEMA
        )
        self.assertEqual(provenance["aosp_tag"], self.module.AOSP_TAG)
        self.assertEqual(
            provenance["aosp_project"],
            self.module.SYSTEMUI_COMPACT_QS_SOURCE_PROJECT,
        )
        self.assertEqual(
            provenance["aosp_project_revision"],
            self.module.SYSTEMUI_COMPACT_QS_SOURCE_PROJECT_REVISION,
        )
        self.assertEqual(
            provenance["patch"],
            {
                "path": self.module.SYSTEMUI_COMPACT_QS_PATCH_RELATIVE,
                "sha256": self.module.SYSTEMUI_COMPACT_QS_PATCH_SHA256,
            },
        )
        self.assertEqual(
            provenance["helper"],
            {
                "path": self.module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE,
                "sha256": self.module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256,
            },
        )
        self.assertEqual(
            [
                {
                    key: record[key]
                    for key in (
                        "path",
                        "blob_sha1",
                        "before_sha256",
                        "after_sha256",
                    )
                }
                for record in provenance["source_files"]
            ],
            list(self.module.SYSTEMUI_COMPACT_QS_SOURCE_FILES),
        )
        self.assertEqual(
            provenance["layout_contract"],
            self.module.SYSTEMUI_COMPACT_QS_LAYOUT_CONTRACT,
        )
        self.assertEqual(
            provenance["composition"],
            self.module.SYSTEMUI_COMPACT_QS_COMPOSITION_CONTRACT,
        )
        self.assertEqual(provenance["scope"], self.module.SYSTEMUI_COMPACT_QS_SCOPE)
        self.assertFalse(provenance["runtime_verified"])

    def test_worker_hash_pins_reject_stale_packager_contract(self) -> None:
        helper_path = REPO / self.module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE
        patch_path = REPO / self.module.SYSTEMUI_COMPACT_QS_PATCH_RELATIVE
        provenance_path = REPO / self.module.SYSTEMUI_COMPACT_QS_PROVENANCE_RELATIVE
        observed = {
            "helper": hashlib.sha256(helper_path.read_bytes()).hexdigest(),
            "patch": hashlib.sha256(patch_path.read_bytes()).hexdigest(),
            "provenance": hashlib.sha256(provenance_path.read_bytes()).hexdigest(),
        }
        expected = {
            "helper": self.module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256,
            "patch": self.module.SYSTEMUI_COMPACT_QS_PATCH_SHA256,
            "provenance": self.module.SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256,
        }
        self.assertEqual(observed, expected)

    def _valid_receipt_payload(self) -> dict[str, object]:
        return {
            "aosp_tag": self.module.AOSP_TAG,
            "composition": dict(self.module.SYSTEMUI_COMPACT_QS_COMPOSITION_CONTRACT),
            "layout_contract": dict(self.module.SYSTEMUI_COMPACT_QS_LAYOUT_CONTRACT),
            "patch": {
                "path": self.module.SYSTEMUI_COMPACT_QS_PATCH_RELATIVE,
                "sha256": self.module.SYSTEMUI_COMPACT_QS_PATCH_SHA256,
            },
            "runtime_verified": False,
            "schema": self.module.SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_SCHEMA,
            "source_files": [
                dict(record) for record in self.module.SYSTEMUI_COMPACT_QS_SOURCE_FILES
            ],
            "source_inventory_roles": dict(
                self.module.SYSTEMUI_COMPACT_QS_SOURCE_INVENTORY_ROLES
            ),
            "source_project": self.module.SYSTEMUI_COMPACT_QS_SOURCE_PROJECT,
            "source_project_revision": self.module.SYSTEMUI_COMPACT_QS_SOURCE_PROJECT_REVISION,
            "status": "applied",
        }

    def _validation_inputs(
        self,
        payload: dict[str, object],
        *,
        patch_hash: str | None = None,
        script_hash: str | None = None,
    ) -> tuple[Path, dict[str, str], dict[str, str], dict[str, str]]:
        if patch_hash is not None:
            patch = payload["patch"]
            assert isinstance(patch, dict)
            patch["sha256"] = patch_hash
        receipt = self.root / self.module.SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        records["systemui-compact-qs-patch-report-export"] = receipt_sha
        records["systemui-compact-qs-patch-report"] = "e" * 64
        if patch_hash is not None:
            records["systemui-compact-qs-patch"] = patch_hash
        if script_hash is not None:
            records["systemui-compact-qs-patch-script"] = script_hash
        guest_fields = {
            "systemui_compact_qs_patch_script": "/srv/meomeoplayer/source/GuestOS/systemui/apply-compact-qs-patch.py",
            "systemui_compact_qs_patch_script_sha256": records[
                "systemui-compact-qs-patch-script"
            ],
            "systemui_compact_qs_patch": "/srv/meomeoplayer/source/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch",
            "systemui_compact_qs_patch_sha256": records["systemui-compact-qs-patch"],
            "systemui_compact_qs_provenance": "/srv/meomeoplayer/source/GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs.json",
            "systemui_compact_qs_provenance_sha256": records["systemui-compact-qs-provenance"],
            "systemui_compact_qs_patch_status": "applied",
            "systemui_compact_qs_source_revision": self.module.SYSTEMUI_COMPACT_QS_SOURCE_PROJECT_REVISION,
            "systemui_compact_qs_patch_report": "/srv/meomeoplayer/source/.meomeoplayer-systemui-compact-qs-patch.json",
            "systemui_compact_qs_patch_report_sha256": records[
                "systemui-compact-qs-patch-report"
            ],
            "systemui_compact_qs_patch_report_export": "/srv/meomeoplayer/out/meomeoplayer-systemui-compact-qs-patch.json",
            "systemui_compact_qs_patch_report_export_sha256": receipt_sha,
            "systemui_compact_qs_runtime_verified": "false",
        }
        artifacts = {self.module.SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME: receipt_sha}
        return receipt, records, artifacts, guest_fields

    def test_accepts_full_systemui_receipt_contract(self) -> None:
        receipt, records, artifacts, guest_fields = self._validation_inputs(
            self._valid_receipt_payload()
        )
        validated = self.module.validate_systemui_compact_qs_patch_receipt(
            receipt,
            records,
            artifacts,
            guest_fields,
        )
        self.assertEqual(validated["status"], "applied")

    def test_accepts_legacy_inventory_without_systemui_rows(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = "".join(
            line
            for line in source.splitlines(keepends=True)
            if not line.startswith("systemui-compact-qs-")
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        self.assertNotIn("systemui-compact-qs-patch", records)

    def test_accepts_v18_predecessor_inventory_row(self) -> None:
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        self.assertEqual(
            records["systemui-compact-qs-v18-patch"],
            self.module.SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256,
        )

    def test_accepts_v19_predecessor_inventory_row(self) -> None:
        records = self.module.parse_guest_source_inventory(self.source_inventory)
        self.assertEqual(
            records["systemui-compact-qs-v19-patch"],
            self.module.SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256,
        )

    def test_rejects_v18_predecessor_row_with_unexpected_path(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = source.replace(
            "/srv/meomeoplayer/source/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v18.patch",
            "/srv/meomeoplayer/source/GuestOS/systemui/patches/other.patch",
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "unexpected systemui-compact-qs-v18-patch path",
        ):
            self.module.parse_guest_source_inventory(self.source_inventory)

    def test_rejects_v19_predecessor_row_with_unexpected_path(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = source.replace(
            "/srv/meomeoplayer/source/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v19.patch",
            "/srv/meomeoplayer/source/GuestOS/systemui/patches/other.patch",
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "unexpected systemui-compact-qs-v19-patch path",
        ):
            self.module.parse_guest_source_inventory(self.source_inventory)

    def test_rejects_v18_predecessor_row_with_unreviewed_hash(self) -> None:
        receipt, records, artifacts, guest_fields = self._validation_inputs(
            self._valid_receipt_payload()
        )
        records["systemui-compact-qs-v18-patch"] = "0" * 64
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "SystemUI compact QS V18 predecessor",
        ):
            self.module.validate_systemui_compact_qs_patch_receipt(
                receipt,
                records,
                artifacts,
                guest_fields,
            )

    def test_rejects_v19_predecessor_row_with_unreviewed_hash(self) -> None:
        receipt, records, artifacts, guest_fields = self._validation_inputs(
            self._valid_receipt_payload()
        )
        records["systemui-compact-qs-v19-patch"] = "0" * 64
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "SystemUI compact QS V19 predecessor",
        ):
            self.module.validate_systemui_compact_qs_patch_receipt(
                receipt,
                records,
                artifacts,
                guest_fields,
            )

    def test_rejects_current_receipt_without_v18_predecessor_role(self) -> None:
        receipt, records, artifacts, guest_fields = self._validation_inputs(
            self._valid_receipt_payload()
        )
        del records["systemui-compact-qs-v18-patch"]
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "missing systemui-compact-qs-v18-patch",
        ):
            self.module.validate_systemui_compact_qs_patch_receipt(
                receipt,
                records,
                artifacts,
                guest_fields,
            )

    def test_rejects_partial_compact_qs_predecessor_inventory(self) -> None:
        source = self.source_inventory.read_text(encoding="utf-8")
        source = "".join(
            line
            for line in source.splitlines(keepends=True)
            if not line.startswith("systemui-compact-qs-alpha2-provenance ")
        )
        self.source_inventory.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "compact QS predecessor records must be complete",
        ):
            self.module.parse_guest_source_inventory(self.source_inventory)

    def test_rejects_self_consistent_modified_systemui_patch_and_helper(self) -> None:
        cases = (
            ("patch", {"patch_hash": "1" * 64}),
            ("helper", {"script_hash": "2" * 64}),
        )
        for name, overrides in cases:
            with self.subTest(name=name):
                receipt, records, artifacts, guest_fields = self._validation_inputs(
                    self._valid_receipt_payload(),
                    **overrides,
                )
                with self.assertRaisesRegex(self.module.PackagingError, "reviewed SystemUI source"):
                    self.module.validate_systemui_compact_qs_patch_receipt(
                        receipt,
                        records,
                        artifacts,
                        guest_fields,
                    )

    def test_rejects_unreviewed_systemui_receipt_contract(self) -> None:
        cases = (
            ("source_project_revision", "0" * 40, "source project revision"),
            ("source_files", [], "source_files"),
            ("layout_contract", {"fixed_footer": False}, "layout_contract"),
            ("composition", {"required_order": ["compact-qs"]}, "composition"),
            (
                "source_inventory_roles",
                {"patch": "unreviewed"},
                "source_inventory_roles",
            ),
            ("runtime_verified", True, "runtime_verified"),
        )
        for field, value, message in cases:
            with self.subTest(field=field):
                payload = copy.deepcopy(self._valid_receipt_payload())
                payload[field] = value
                receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
                with self.assertRaisesRegex(self.module.PackagingError, message):
                    self.module.validate_systemui_compact_qs_patch_receipt(
                        receipt,
                        records,
                        artifacts,
                        guest_fields,
                    )


if __name__ == "__main__":
    unittest.main()
