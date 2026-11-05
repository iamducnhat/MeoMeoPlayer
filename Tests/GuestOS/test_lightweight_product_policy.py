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
            "EasterEgg",
            "PhotoTable",
            "DeviceAsWebcam",
            "LiveWallpapersPicker",
            "DeviceDiagnostics",
            "Traceur",
        ):
            self.assertIn(f'"{module}"', blueprint)
        self.assertRegex(
            blueprint,
            r'name: "MeoMeoBrowserLegacyOptionalAppOverrides"[\s\S]*?overrides: \["Browser2"\]',
        )
        lightweight_block = blueprint.split('name: "MeoMeoLightweightOptionalAppOverrides"', 1)[1]
        lightweight_block = lightweight_block.split('name: "MeoMeoBrowserLegacyOptionalAppOverrides"', 1)[0]
        self.assertNotIn('"Browser2"', lightweight_block)

    def test_build_only_removals_are_inventory_backed_and_separate_from_runtime(self) -> None:
        policy = json.loads(POLICY.read_text())
        removed = policy["build_only_optional_removals"]
        self.assertEqual(
            {entry["module"] for entry in removed},
            {
                "EasterEgg",
                "PhotoTable",
                "DeviceAsWebcam",
                "LiveWallpapersPicker",
                "DeviceDiagnostics",
                "Traceur",
            },
        )
        self.assertEqual(
            policy["build_only_optional_removal_measurement"]["sum_logical_installed_bytes"],
            31_188_410,
        )
        self.assertTrue(all(entry["runtime_profile_changed"] is False for entry in removed))
        self.assertIn("not a prediction", policy["build_only_optional_removal_measurement"]["caveat"])
        self.assertIn("already selects release ART", policy["build_artifact_slimming"]["savings_status"])
        by_module = {entry["module"]: entry for entry in removed}
        self.assertEqual(by_module["DeviceDiagnostics"]["logical_installed_bytes"], 15_071_459)
        self.assertEqual(by_module["Traceur"]["logical_installed_bytes"], 5_593_844)
        self.assertIn("Quick Settings tile", by_module["Traceur"]["tradeoff"])
        self.assertIn("perfetto, traced, traced_perf, traced_probes, atrace", by_module["Traceur"]["tradeoff"])

    def test_erofs_candidate_declares_measured_profile_capacity(self) -> None:
        product = PRODUCT_MK.read_text()
        policy = json.loads(POLICY.read_text())
        fs = policy["read_only_filesystem"]
        self.assertIn("EMULATOR_RO_PARTITION_FS := erofs", product)
        for partition in ("SYSTEM", "SYSTEM_EXT", "PRODUCT", "VENDOR"):
            self.assertIn(f"BOARD_{partition}IMAGE_FILE_SYSTEM_TYPE :=", product)
        self.assertEqual(fs["partitions"], ["system", "system_ext", "product", "vendor"])
        self.assertIn("16384-byte", fs["compression"])
        self.assertIn("MEOMEO_DYNAMIC_PARTITIONS_MIB := 1024", product)
        self.assertIn(
            "ifneq ($(wildcard $(MEOMEO_DEVICE_PATH)/gms/Android.bp),)\n"
            "MEOMEO_DYNAMIC_PARTITIONS_MIB := 1536\nendif",
            product,
        )
        self.assertIn("ifeq ($(MEOMEO_LIGHTWEIGHT_PROFILE),full)\nMEOMEO_DYNAMIC_PARTITIONS_MIB := 2048", product)
        self.assertIn("expr $(MEOMEO_DYNAMIC_PARTITIONS_MIB) \\* 1048576", product)
        self.assertIn("983.777 MiB", fs["capacity"])
        self.assertIn("1 GiB", fs["capacity"])
        self.assertIn("1.5 GiB", fs["capacity"])
        self.assertIn("2 GiB", fs["capacity"])
        self.assertIn("1,031,565,312 bytes", fs["expected_savings"])
        self.assertIn("from 3 GiB to 1 GiB", fs["expected_savings"])
        self.assertIn("BOARD_SYSTEMIMAGE_PARTITION_RESERVED_SIZE=67108864", " ".join(fs["source_evidence"]))

    def test_debug_slimming_flags_preserve_userdebug_and_document_jdwp_tradeoff(self) -> None:
        product = PRODUCT_MK.read_text()
        policy = json.loads(POLICY.read_text())
        settings = policy["build_artifact_slimming"]
        self.assertIn("PRODUCT_ART_TARGET_INCLUDE_DEBUG_BUILD := false", product)
        self.assertIn("PRODUCT_MINIMIZE_JAVA_DEBUG_INFO := true", product)
        self.assertEqual(settings["build_variant"], "userdebug")
        self.assertIn("JDWP", settings["tradeoff"])
        claims = {entry["source"]: entry["claim"] for entry in policy["evidence"]}
        self.assertIn(
            "local-variable/type tables",
            claims["https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/target/product/go_defaults_common.mk"],
        )

    def test_policy_explains_aosp_inheritance_and_override_evidence(self) -> None:
        policy = json.loads(POLICY.read_text())
        claims = {entry["source"]: entry["claim"] for entry in policy["evidence"]}
        product_source = "https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/core/product.mk"
        main_source = "https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/core/main.mk"
        self.assertIn("@inherit", claims[product_source])
        self.assertIn("module-overrides", claims[main_source])


if __name__ == "__main__":
    unittest.main()
