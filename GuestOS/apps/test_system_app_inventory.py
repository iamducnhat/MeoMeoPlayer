#!/usr/bin/env python3
"""Focused checks for the read-only system-app inventory policy artifact."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = Path(__file__).with_name("system-app-inventory.py")
ARTIFACT = Path(__file__).with_name("system-app-inventory.json")
spec = importlib.util.spec_from_file_location("system_app_inventory", SCRIPT)
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class SystemAppInventoryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.artifact = json.loads(ARTIFACT.read_text(encoding="utf-8"))
        cls.by_package = {
            item["package"]: item for item in cls.artifact["observed_packages"]
        }

    def test_artifact_is_bound_to_the_saved_180_package_snapshot(self) -> None:
        self.assertEqual(self.artifact["schema"], "meomeo.system-app-inventory.v1")
        self.assertEqual(self.artifact["snapshot"]["package_count"], 180)
        self.assertEqual(self.artifact["snapshot"]["unique_package_count"], 180)
        self.assertEqual(
            self.artifact["snapshot"]["inventory"]["sha256"],
            "816342dd986d494fef5f5bb0264e41f978efd160a8d27d37430a00b8b474609d",
        )
        self.assertEqual(len(self.by_package), 180)

    def test_current_modernization_and_missing_browser_are_explicit(self) -> None:
        self.assertEqual(
            self.artifact["modernization"]["source_implemented_packages"],
            [
                "com.android.deskclock",
                "com.android.documentsui",
                "dev.meomeoplayer.home",
                "dev.meomeoplayer.root",
            ],
        )
        self.assertEqual(
            self.artifact["modernization"]["source_expected_product_surfaces_not_observed"],
            ["dev.meomeoplayer.browser"],
        )
        self.assertEqual(self.artifact["modernization"]["runtime_verified_packages"], [])
        self.assertEqual(
            self.artifact["modernization"]["runtime_verification"]["status"],
            "not_verified",
        )
        self.assertEqual(
            self.artifact["status"],
            "readonly_snapshot_source_bound_runtime_unverified",
        )
        self.assertTrue(
            all(
                item["role"] != "modernized_product_surface"
                for item in self.artifact["observed_packages"]
            )
        )
        self.assertIn("com.android.dialer", self.artifact["modernization"]["untouched_installed_user_surfaces"])
        self.assertIn("com.android.messaging", self.artifact["modernization"]["untouched_installed_user_surfaces"])
        self.assertIn("com.android.settings", self.artifact["modernization"]["untouched_installed_user_surfaces"])

    def test_calendar_contacts_providers_are_kept_when_ui_packages_are_absent(self) -> None:
        for package in ("com.android.providers.calendar", "com.android.providers.contacts"):
            self.assertEqual(self.by_package[package]["role"], "protected_provider_or_storage")
        safe_disable = {
            item["package"]: item
            for item in self.artifact["lightweight_policy"]["safe_disable_user"]
        }
        self.assertTrue(
            all(not item["installed_in_snapshot"] for item in safe_disable.values())
        )
        for package in (
            "com.android.calendar",
            "com.android.contacts",
            "com.android.gallery3d",
        ):
            self.assertFalse(safe_disable[package]["installed_in_snapshot"])
            self.assertEqual(safe_disable[package]["decision"], "not_observed_in_snapshot")

    def test_show_system_apps_is_installed_launcher_policy_not_removal_restore(self) -> None:
        contract = self.artifact["home_contract"]
        self.assertIn("com.android.dialer", contract["default_hidden_packages"])
        self.assertIn("com.android.documentsui", contract["default_hidden_packages"])
        self.assertIn("com.android.documentsui", contract["pinned_product_tools"])
        self.assertIn("absent packages", contract["show_system_apps_scope"])
        self.assertIn("provider rows", contract["show_system_apps_scope"])

    def test_hidden_list_is_derived_from_home_source(self) -> None:
        self.assertEqual(
            self.artifact["home_contract"]["default_hidden_packages"],
            sorted(module.parse_home_hidden_packages()),
        )

    def test_stale_non_installable_override_is_reported_without_runtime_action(self) -> None:
        finding = self.artifact["unexpected_snapshot_findings"][
            "non_installable_override_artifact"
        ]
        self.assertIsNotNone(finding)
        self.assertFalse(finding["source_declares_installable"])
        self.assertIn("mismatch", finding["interpretation"])

    def test_parser_rejects_duplicate_package_rows(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "packages.txt"
            path.write_text(
                "package:/system/app/A.apk=com.example.a\n"
                "package:/system/app/B.apk=com.example.a\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ValueError, "duplicate package"):
                module.parse_packages(path)


if __name__ == "__main__":
    unittest.main()
