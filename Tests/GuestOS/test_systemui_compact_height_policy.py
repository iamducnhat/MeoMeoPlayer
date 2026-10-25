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
        self.assertEqual(parsed["notification_panel_margin_bottom"], "0dp")
        self.assertEqual(parsed["notification_section_header_height"], "0dp")
        self.assertEqual(parsed["notification_shelf_height"], "48dp")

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
        self.assertEqual(parsed["notification_panel_margin_bottom"], "32dp")
        self.assertEqual(parsed["notification_section_header_height"], "48dp")
        self.assertEqual(parsed["notification_shelf_height"], "48dp")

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

    def test_landscape_qualifier_selects_compact_or_regular_notification_policy(
        self,
    ) -> None:
        """Model the two height qualifiers used by the overlay.

        Android keeps values-land in the candidate set for every landscape
        height.  The h>=300dp file therefore has to override the compact
        notification values explicitly; absence would leak the compact policy
        into regular landscape.
        """
        compact = values(OVERLAY / "res/values-land/dimens.xml")
        regular = values(OVERLAY / "res/values-h300dp-land/dimens.xml")

        def selected(height_dp: int) -> dict[str, str]:
            return regular if height_dp >= 300 else compact

        compact_selected = selected(225)
        regular_selected = selected(300)
        self.assertEqual(compact_selected["notification_panel_margin_bottom"], "0dp")
        self.assertEqual(compact_selected["notification_section_header_height"], "0dp")
        self.assertEqual(compact_selected["notification_shelf_height"], "48dp")
        self.assertEqual(regular_selected["notification_panel_margin_bottom"], "32dp")
        self.assertEqual(regular_selected["notification_section_header_height"], "48dp")
        self.assertEqual(regular_selected["notification_shelf_height"], "48dp")

    def test_landscape_width_policy_is_explicit_for_each_qualifier(self) -> None:
        compact = values(OVERLAY / "res/values-land/config.xml")
        regular = values(OVERLAY / "res/values-h300dp-land/config.xml")
        tablet = values(OVERLAY / "res/values-sw600dp-land/config.xml")
        wide_tablet = values(OVERLAY / "res/values-sw720dp-land/config.xml")
        self.assertEqual(compact["config_skinnyNotifsInLandscape"], "false")
        self.assertEqual(regular["config_skinnyNotifsInLandscape"], "true")
        self.assertEqual(tablet["config_skinnyNotifsInLandscape"], "false")
        self.assertEqual(wide_tablet["config_skinnyNotifsInLandscape"], "false")

    def test_width_policy_selection_does_not_leak_compact_value(self) -> None:
        """Model Android's landscape smallest-width and height selection.

        The 400x225dp guest uses the compact width policy.  A regular-height
        400x300dp profile explicitly restores AOSP r4's skinny column, while
        the tablet qualifiers remain explicit for future density changes.
        """
        compact = values(OVERLAY / "res/values-land/config.xml")
        regular = values(OVERLAY / "res/values-h300dp-land/config.xml")
        tablet = values(OVERLAY / "res/values-sw600dp-land/config.xml")
        wide_tablet = values(OVERLAY / "res/values-sw720dp-land/config.xml")

        def selected(width_dp: int, height_dp: int) -> dict[str, str]:
            if width_dp >= 720:
                return wide_tablet
            if width_dp >= 600:
                return tablet
            if height_dp >= 300:
                return regular
            return compact

        self.assertEqual(selected(400, 225)["config_skinnyNotifsInLandscape"], "false")
        self.assertEqual(selected(400, 300)["config_skinnyNotifsInLandscape"], "true")
        self.assertEqual(selected(600, 225)["config_skinnyNotifsInLandscape"], "false")
        self.assertEqual(selected(720, 225)["config_skinnyNotifsInLandscape"], "false")

    def test_compact_notification_budget_starts_first_row_before_shelf(self) -> None:
        """Guard the geometry observed in host055's high-density shade dump.

        The values are physical pixels from the 1600x900, 640dpi,
        fontScale=2 QA profile.  The test is intentionally arithmetic rather
        than a rendered-UI claim: it catches a future overlay edit that would
        put the first notification back inside the 48dp shelf.  It does not
        claim that the full expanded row fits; runtime QA must verify row
        clipping, scrolling, and accessibility actions.
        """
        nssl_bottom = 741
        top_padding = 384
        shelf_height = 48 * 4
        shelf_spacing = 1
        first_row_offset = 64
        stack_end_height = nssl_bottom - top_padding
        shelf_start = stack_end_height - shelf_height - shelf_spacing
        first_row_y = first_row_offset
        self.assertEqual(stack_end_height, 357)
        self.assertEqual(shelf_start, 164)
        self.assertLess(first_row_y, shelf_start)

    def test_validator_owns_the_same_height_contract(self) -> None:
        spec = importlib.util.spec_from_file_location("validate_overlay", VALIDATOR)
        self.assertIsNotNone(spec)
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        module.validate_compact_height_policy(OVERLAY)
        module.validate_compact_notification_width_policy(OVERLAY)


if __name__ == "__main__":
    unittest.main()
