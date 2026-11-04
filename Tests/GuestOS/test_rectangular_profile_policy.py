from __future__ import annotations

import runpy
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
OVERLAY = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages"
    / "SystemUI/res/values/rectangular_display.xml"
)
FRAMEWORK_OVERLAY = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/core/res/res/values"
    / "config.xml"
)
PRODUCT_MK = ROOT / "GuestOS/device/meomeo/meomeo_arm64/meomeo_arm64.mk"
VALIDATOR = ROOT / "GuestOS/systemui/rectangular-profile/validate-rectangular-profile.py"
README = ROOT / "GuestOS/systemui/rectangular-profile/README.md"
GUEST_README = ROOT / "GuestOS/README.md"


class RectangularProfilePolicyTests(unittest.TestCase):
    def test_systemui_fallback_clears_r4_camera_protection(self) -> None:
        root = ET.parse(OVERLAY).getroot()
        values = {
            child.attrib["name"]: "" if child.text is None else " ".join(child.text.split())
            for child in root
        }
        expected_empty = {
            "config_frontBuiltInDisplayCutoutProtection",
            "config_protectedCameraId",
            "config_protectedPhysicalCameraId",
            "config_protectedScreenUniqueId",
            "config_innerBuiltInDisplayCutoutProtection",
            "config_protectedInnerCameraId",
            "config_protectedInnerPhysicalCameraId",
            "config_protectedInnerScreenUniqueId",
            "config_cameraProtectionExcludedPackages",
        }
        self.assertEqual(
            {name for name in expected_empty if values.get(name) == ""},
            expected_empty,
        )
        self.assertEqual(values["config_enableDisplayCutoutProtection"], "false")

    def test_validator_is_source_owned_and_profile_contract_is_explicit(self) -> None:
        self.assertTrue(VALIDATOR.is_file())
        contract = README.read_text(encoding="utf-8")
        self.assertIn("hw.device.name=meomeo_rectangular", contract)
        self.assertIn("hw.device.name=pixel_5  ->  hw.device.name=meomeo_rectangular", contract)
        self.assertIn("higher-priority runtime Pixel RRO", contract)
        self.assertIn("cmd overlay disable --user 0", contract)
        self.assertIn("cmd overlay disable --user current", contract)
        self.assertIn("-feature -DeviceSkinOverlay", contract)

    def test_validator_accepts_the_checked_in_overlay(self) -> None:
        namespace = runpy.run_path(str(VALIDATOR), run_name="rectangular_profile_test")
        values = namespace["parse_values"](OVERLAY)
        expected = namespace["SYSTEMUI_VALUES"]
        self.assertEqual(values, expected)

    def test_physical_navigation_contract_is_explicit(self) -> None:
        root = ET.parse(FRAMEWORK_OVERLAY).getroot()
        values = {
            child.attrib["name"]: "" if child.text is None else " ".join(child.text.split())
            for child in root
        }
        self.assertEqual(values["config_showNavigationBar"], "false")
        self.assertEqual(values["config_navBarInteractionMode"], "0")
        self.assertIn("qemu.hw.mainkeys=1", PRODUCT_MK.read_text(encoding="utf-8"))

        contract = README.read_text(encoding="utf-8")
        self.assertIn("physical navigation mode", contract.lower())
        self.assertIn("com.android.internal.systemui.navbar.threebutton", contract)
        self.assertIn("cmd overlay lookup", contract)

    def test_power_menu_default_is_global_actions_without_assistant_setting(self) -> None:
        root = ET.parse(FRAMEWORK_OVERLAY).getroot()
        values = {
            child.attrib["name"]: "" if child.text is None else " ".join(child.text.split())
            for child in root
        }
        # Android 16 r4 maps 1 to LONG_PRESS_POWER_GLOBAL_ACTIONS and 5 to
        # the assistant. The product has no assistant surface, so the overlay
        # must keep long-press Power on native Global Actions by default.
        self.assertEqual(values["config_longPressOnPowerBehavior"], "1")
        self.assertEqual(
            values["config_longPressOnPowerForAssistantSettingAvailable"],
            "false",
        )

        contract = GUEST_README.read_text(encoding="utf-8")
        self.assertIn("LONG_PRESS_POWER_GLOBAL_ACTIONS", contract)
        self.assertIn("POWER_BUTTON_LONG_PRESS", contract)


if __name__ == "__main__":
    unittest.main()
