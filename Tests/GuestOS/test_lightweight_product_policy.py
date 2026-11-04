from __future__ import annotations

import json
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
PRODUCT_MK = ROOT / "GuestOS/device/meomeo/meomeo_arm64/meomeo_arm64.mk"
ANDROID_BP = ROOT / "GuestOS/device/meomeo/meomeo_arm64/Android.bp"
POLICY = ROOT / "GuestOS/device/meomeo/meomeo_arm64/lightweight-policy.json"


class LightweightProductPolicyTests(unittest.TestCase):
    def test_policy_has_eight_safe_packages_and_runtime_receipt_contract(self) -> None:
        policy = json.loads(POLICY.read_text())
        safe = {
            package
            for entry in policy["safe_disable_user"]
            for package in entry["package_names"]
        }
        self.assertEqual(
            safe,
            {
                "com.android.browser",
                "com.android.calendar",
                "com.android.camera2",
                "com.android.contacts",
                "com.android.dreams.basic",
                "com.android.email",
                "com.android.gallery3d",
                "com.android.music",
            },
        )
        runtime = policy["runtime_profile"]
        self.assertTrue(runtime["default_for_managed_guest"])
        self.assertTrue(runtime["explicit_opt_in_for_external_guest"])
        self.assertEqual(runtime["operation"], "disable-user-only")
        self.assertEqual(runtime["restoration"], "receipt-only")

    def test_build_uses_final_module_overrides_instead_of_local_filter(self) -> None:
        product = PRODUCT_MK.read_text()
        blueprint = ANDROID_BP.read_text()
        self.assertNotIn("PRODUCT_PACKAGES := $(filter-out", product)
        self.assertIn("PRODUCT_PACKAGES += MeoMeoLightweightOptionalAppOverrides", product)
        self.assertRegex(product, r"PRODUCT_PACKAGES \+= \\\s+MeoMeoHome \\\s+MeoMeoBrowser")
        self.assertRegex(
            product,
            r"PRODUCT_PACKAGES \+= MeoMeoBrowserLegacyOptionalAppOverrides",
        )
        self.assertRegex(product, r"ifeq \(\$\(MEOMEO_LIGHTWEIGHT_PROFILE\),gaming_4gb\)")
        self.assertIn('name: "MeoMeoLightweightOptionalAppOverrides"', blueprint)
        self.assertIn('name: "MeoMeoBrowser"', blueprint)
        self.assertIn('name: "MeoMeoBrowserLegacyOptionalAppOverrides"', blueprint)
        self.assertIn("installable: false", blueprint)
        for module in (
            "BasicDreams",
            "Calendar",
            "Camera2",
            "Contacts",
            "Gallery2",
            "Email",
            "Music",
        ):
            self.assertIn(f'"{module}"', blueprint)
        self.assertRegex(
            blueprint,
            r'name: "MeoMeoBrowserLegacyOptionalAppOverrides"[\s\S]*?overrides: \["Browser2"\]',
        )
        lightweight_block = blueprint.split('name: "MeoMeoLightweightOptionalAppOverrides"', 1)[1]
        lightweight_block = lightweight_block.split('name: "MeoMeoBrowserLegacyOptionalAppOverrides"', 1)[0]
        self.assertNotIn('"Browser2"', lightweight_block)

    def test_policy_explains_aosp_inheritance_and_override_evidence(self) -> None:
        policy = json.loads(POLICY.read_text())
        claims = {entry["source"]: entry["claim"] for entry in policy["evidence"]}
        product_source = "https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/core/product.mk"
        main_source = "https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/core/main.mk"
        self.assertIn("@inherit", claims[product_source])
        self.assertIn("module-overrides", claims[main_source])


if __name__ == "__main__":
    unittest.main()
