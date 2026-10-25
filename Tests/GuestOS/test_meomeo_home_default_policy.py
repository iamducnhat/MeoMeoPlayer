from __future__ import annotations

import re
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
HOME_MANIFEST = ROOT / "GuestTools/MeoMeoHome/AndroidManifest.xml"
PRODUCT_BP = ROOT / "GuestOS/device/meomeo/meomeo_arm64/Android.bp"
PRODUCT_MK = ROOT / "GuestOS/device/meomeo/meomeo_arm64/meomeo_arm64.mk"
HOME_PRIVAPP_ALLOWLIST = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/permissions/"
    / "privapp-permissions-meomeoplayer-home.xml"
)
ANDROID_NS = "{http://schemas.android.com/apk/res/android}"


class MeoMeoHomeDefaultPolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.manifest = ET.parse(HOME_MANIFEST).getroot()
        cls.product_bp = PRODUCT_BP.read_text(encoding="utf-8")
        cls.product_mk = PRODUCT_MK.read_text(encoding="utf-8")
        cls.home_privapp_allowlist = ET.parse(HOME_PRIVAPP_ALLOWLIST).getroot()

    def _intent_filters(self) -> list[ET.Element]:
        return list(self.manifest.findall(".//activity/intent-filter"))

    def test_home_filter_has_priority_while_launcher_filter_has_none(self) -> None:
        filters = self._intent_filters()
        self.assertEqual(len(filters), 2)

        home_filters = [
            intent_filter
            for intent_filter in filters
            if {
                category.get(ANDROID_NS + "name")
                for category in intent_filter.findall("category")
            }
            >= {"android.intent.category.HOME", "android.intent.category.DEFAULT"}
        ]
        launcher_filters = [
            intent_filter
            for intent_filter in filters
            if "android.intent.category.LAUNCHER"
            in {
                category.get(ANDROID_NS + "name")
                for category in intent_filter.findall("category")
            }
        ]
        self.assertEqual(len(home_filters), 1)
        self.assertEqual(len(launcher_filters), 1)
        self.assertEqual(
            home_filters[0].get(ANDROID_NS + "priority"),
            "100",
        )
        self.assertIsNone(launcher_filters[0].get(ANDROID_NS + "priority"))
        self.assertEqual(
            sum(ANDROID_NS + "priority" in intent_filter.attrib for intent_filter in filters),
            1,
        )

    def test_home_module_is_privileged_and_product_specific(self) -> None:
        match = re.search(
            r"android_app\s*\{\s*"
            r"name: \"MeoMeoHome\",(?P<body>.*?\n\})",
            self.product_bp,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(match, "The product must define the MeoMeoHome module.")
        assert match is not None
        block = match.group("body")
        self.assertRegex(block, r"(?m)^\s*privileged:\s*true,\s*$")
        self.assertRegex(block, r"(?m)^\s*product_specific:\s*true,\s*$")

    def test_home_privileged_permissions_are_allowlisted_in_product_partition(self) -> None:
        manifest_permissions = {
            permission.get(ANDROID_NS + "name")
            for permission in self.manifest.findall("uses-permission")
        }
        package_nodes = self.home_privapp_allowlist.findall("privapp-permissions")
        self.assertEqual(len(package_nodes), 1)
        self.assertEqual(
            package_nodes[0].get("package"),
            "dev.meomeoplayer.home",
        )
        allowlisted_permissions = {
            permission.get("name")
            for permission in package_nodes[0].findall("permission")
        }
        self.assertEqual(
            allowlisted_permissions,
            {"android.permission.READ_WALLPAPER_INTERNAL"},
        )
        self.assertTrue(
            allowlisted_permissions <= manifest_permissions,
            "the product allowlist must only grant permissions declared by Home",
        )
        self.assertNotIn("deny-permission", {node.tag for node in package_nodes[0]})
        self.assertIn(
            "$(MEOMEO_DEVICE_PATH)/permissions/"
            "privapp-permissions-meomeoplayer-home.xml:"
            "$(TARGET_COPY_OUT_PRODUCT)/etc/permissions/"
            "privapp-permissions-meomeoplayer-home.xml",
            self.product_mk,
        )

    def test_product_inherits_quickstep_and_does_not_remove_it(self) -> None:
        self.assertIn(
            "device/generic/goldfish/64bitonly/product/sdk_phone64_arm64.mk",
            self.product_mk,
        )
        self.assertNotIn("Launcher3QuickStep", self.product_bp)
        self.assertNotIn("Launcher3QuickStep", self.product_mk)
        self.assertNotRegex(
            self.product_mk,
            r"(?im)^\s*(PRODUCT_PACKAGES|PRODUCT_PACKAGES_EXCLUDE).*Launcher3",
        )


if __name__ == "__main__":
    unittest.main()
