"""Offline contract checks for the product-scoped TeleService AOT policy."""

from __future__ import annotations

import json
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
PRODUCT_MK = ROOT / "GuestOS/device/meomeo/meomeo_arm64/meomeo_arm64.mk"
INVENTORY = ROOT / "GuestOS/apps/system-app-inventory.json"
VALIDATION_DOC = ROOT / "Documentation/TeleService-AOT-Validation.md"


class TeleServiceAOTPolicyTests(unittest.TestCase):
    def test_product_adds_only_the_tele_service_module_to_speed_apps(self) -> None:
        product = PRODUCT_MK.read_text(encoding="utf-8")
        speed_block = re.findall(
            r"PRODUCT_DEXPREOPT_SPEED_APPS\s*\+=\s*\\\s*TeleService\b",
            product,
        )
        self.assertEqual(len(speed_block), 1)
        self.assertEqual(product.count("PRODUCT_DEXPREOPT_SPEED_APPS"), 1)
        self.assertNotIn("PRODUCT_DEX_PREOPT_DEFAULT_COMPILER_FILTER", product)
        self.assertNotIn("dalvik.vm.dex2oat", product)
        self.assertNotIn("dalvik.vm.usejit", product)

    def test_inventory_binds_module_path_to_phone_package(self) -> None:
        inventory = json.loads(INVENTORY.read_text(encoding="utf-8"))
        phone = next(
            entry for entry in inventory["observed_packages"]
            if entry["package"] == "com.android.phone"
        )
        self.assertEqual(phone["apk_path"], "/system/priv-app/TeleService/TeleService.apk")
        self.assertEqual(phone["partition"], "system")

    def test_validation_recipe_requires_all_three_independent_signals(self) -> None:
        document = VALIDATION_DOC.read_text(encoding="utf-8")
        required_fragments = (
            'EXPECTED_PRODUCT_OUT="$ANDROID_BUILD_TOP/out/target/product/emu64a"',
            'CONFIG="$SOONG_OUT/dexpreopt-meomeo_arm64.config"',
            '.SpeedApps | index("TeleService") != null',
            'MODULE_INFO="$PRODUCT_OUT/module-info.json"',
            'TeleService/oat/arm64/TeleService.odex',
            '--header-only --oat-file="$ODEX"',
            "compiler-filter[[:space:]]*=[[:space:]]*speed",
            "pm art dump com.android.phone",
            "TeleService\\.odex:[[:space:]]+speed",
            "fresh userdata",
            "cannot waive the Phone/VVM ANR gate",
        )
        for fragment in required_fragments:
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, document)

    def test_document_records_the_measured_v15_baseline(self) -> None:
        document = VALIDATION_DOC.read_text(encoding="utf-8")
        measured_baseline = (
            "45195057380f91787a6581808958e1fbc6ea3d1a",
            "aa007847d94e096ce4301400778f84de803156db368a67cf8dfbac69c5769907",
            "SpeedApps=[]",
            "DisablePreoptModules=[]",
            "compiler-filter = verify",
            "compilation-reason = prebuilt",
            "0c78b2b8a26ac61a0b7206cc107fd029e861e01c41fcad5fb799706f2fbe532c",
        )
        for fragment in measured_baseline:
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, document)

        self.assertNotIn('CONFIG="$PRODUCT_OUT/dexpreopt.config"', document)
        self.assertNotIn('MODULE_INFO="$SOONG_OUT/module-info.json"', document)


if __name__ == "__main__":
    unittest.main()
