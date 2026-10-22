from __future__ import annotations

import importlib.util
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
OVERLAY = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages"
    / "SystemUI"
)
VALIDATOR = ROOT / "GuestOS/systemui/validate-overlay.py"


def values(path: Path) -> dict[str, str]:
    root = ET.parse(path).getroot()
    return {
        child.attrib["name"]: "" if child.text is None else " ".join(child.text.split())
        for child in root
        if child.attrib.get("name")
    }


class SystemUICompactHeightPolicyTests(unittest.TestCase):
    def test_compact_profile_is_font_scale_aware(self) -> None:
        parsed = values(OVERLAY / "res/values-land/dimens.xml")
        self.assertEqual(parsed["large_screen_shade_header_height"], "32sp")
        self.assertEqual(parsed["qs_header_height"], "32sp")
        self.assertEqual(parsed["new_qs_header_non_clickable_element_height"], "32sp")
        self.assertEqual(parsed["qs_header_system_icons_area_height"], "0dp")
        self.assertEqual(parsed["qs_brightness_margin_top"], "0dp")

    def test_regular_profile_restores_aosp_spacing(self) -> None:
        parsed = values(OVERLAY / "res/values-h300dp-land/dimens.xml")
        self.assertEqual(parsed["large_screen_shade_header_height"], "32sp")
        self.assertEqual(parsed["qs_header_height"], "32sp")
        self.assertEqual(parsed["new_qs_header_non_clickable_element_height"], "24sp")
        self.assertEqual(
            parsed["qs_header_system_icons_area_height"],
            "@*android:dimen/quick_qs_offset_height",
        )
        self.assertEqual(parsed["qs_brightness_margin_top"], "8dp")

    def test_regular_portrait_profile_restores_aosp_spacing(self) -> None:
        parsed = values(OVERLAY / "res/values-h300dp/dimens.xml")
        self.assertEqual(
            parsed["qs_header_height"],
            "@*android:dimen/status_bar_height",
        )
        self.assertEqual(parsed["new_qs_header_non_clickable_element_height"], "24sp")
        self.assertEqual(
            parsed["qs_header_system_icons_area_height"],
            "@*android:dimen/quick_qs_offset_height",
        )
        self.assertEqual(parsed["qs_brightness_margin_top"], "8dp")

    def test_compact_profile_keeps_interaction_targets(self) -> None:
        parsed = values(OVERLAY / "res/values/dimens.xml")
        self.assertEqual(parsed["notification_min_interaction_height"], "48dp")
        self.assertEqual(parsed["volume_dialog_tap_target_size"], "48dp")

    def test_validator_owns_the_same_height_contract(self) -> None:
        spec = importlib.util.spec_from_file_location("validate_overlay", VALIDATOR)
        self.assertIsNotNone(spec)
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        module.validate_compact_height_policy(OVERLAY)


if __name__ == "__main__":
    unittest.main()
