from __future__ import annotations

import hashlib
import importlib.util
import json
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
PROVENANCE = ROOT / "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs.json"
QS_FAILURE_FIXTURE = (
    ROOT
    / "Tests/GuestOS/fixtures/systemui-quick-settings-dpi640-font2-header-clipped.xml"
)


def values(path: Path) -> dict[str, str]:
    root = ET.parse(path).getroot()
    return {
        child.attrib["name"]: "" if child.text is None else " ".join(child.text.split())
        for child in root
        if child.attrib.get("name")
    }


def bounds_for_resource(path: Path, resource_id: str) -> tuple[int, int, int, int]:
    root = ET.parse(path).getroot()
    for node in root.iter("node"):
        if node.attrib.get("resource-id") != resource_id:
            continue
        raw = node.attrib["bounds"]
        left_top, right_bottom = raw.split("][")
        left, top = (int(value) for value in left_top[1:].split(","))
        right, bottom = (int(value) for value in right_bottom[:-1].split(","))
        return left, top, right, bottom
    raise AssertionError(f"fixture is missing {resource_id}")


class SystemUICompactHeightPolicyTests(unittest.TestCase):
    def test_height_policy_provenance_binds_overlay_bytes(self) -> None:
        record = json.loads(PROVENANCE.read_text(encoding="utf-8"))
        policy = record["height_policy"]
        self.assertEqual(
            policy["aosp_source_revision"],
            "45034f0663f960d9ee5fb0a101a4732b71f6e2f4",
        )
        reference = policy["resource_reference_contract"]
        self.assertEqual(reference["target_package"], "com.android.systemui")
        h400_reference = reference["h400_qs_panel_padding_top"]
        self.assertEqual(
            h400_reference["overlay_value"],
            "8dp",
        )
        self.assertEqual(
            h400_reference["aosp_path"],
            "frameworks/base/packages/SystemUI/res/values-land/dimens.xml",
        )
        self.assertEqual(
            h400_reference["aosp_blob_sha1"],
            "70ae5c1832af8e99977e5a5ccfa6e918e1b1159a",
        )
        self.assertEqual(h400_reference["aosp_phone_landscape_value"], "8dp")
        self.assertEqual(
            policy["actual_profile"]["header_slot"],
            "32dp fixed non-interactive parent slots for large_screen_shade_header_height "
            "and qs_header_height; date/system-icon content remains 32sp",
        )
        failure = policy["actual_profile"]["failure_observation"]
        self.assertEqual(failure["visible_first_tile_height_px"], 180)
        self.assertEqual(failure["required_interaction_height_px"], 192)
        self.assertEqual(
            policy["compact_parent_header_contract"]["compact_value"], "32dp"
        )
        qualifiers = policy["qualifiers"]
        self.assertEqual(len(qualifiers), 3)
        for qualifier in qualifiers:
            path = ROOT / qualifier["path"]
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            self.assertEqual(digest, qualifier["sha256"], qualifier["path"])

    def test_compact_profile_pins_parent_header_geometry_but_keeps_text_scaled(self) -> None:
        parsed = values(OVERLAY / "res/values-land/dimens.xml")
        self.assertEqual(parsed["large_screen_shade_header_height"], "32dp")
        self.assertEqual(parsed["qs_header_height"], "32dp")
        self.assertEqual(parsed["new_qs_header_non_clickable_element_height"], "32sp")
        self.assertEqual(parsed["qs_header_system_icons_area_height"], "0dp")
        self.assertEqual(parsed["qs_brightness_margin_top"], "0dp")
        self.assertEqual(parsed["qs_panel_padding_top"], "4dp")
        self.assertEqual(parsed["meomeo_qs_compact_top_spacing"], "4dp")
        self.assertEqual(parsed["meomeo_qs_compact_section_spacing"], "4dp")
        self.assertEqual(parsed["overlay_qs_layout_brightness_thumb_height"], "48dp")
        self.assertEqual(parsed["notification_panel_margin_bottom"], "0dp")
        self.assertEqual(parsed["notification_section_header_height"], "0dp")
        self.assertEqual(parsed["notification_shelf_height"], "48dp")

    def test_dpi640_font2_failure_fixture_is_header_budget_regression(self) -> None:
        """The retained V14 hierarchy proves the exact short-height failure.

        The first tile is clickable and large enough in its raw bounds, but the
        fixed QS viewport clips it to 180px.  The source fix changes only the
        parent header from the measured 144px to 32dp (128px at 640dpi), so
        the tile becomes 196px visible while the 119px date still fits.
        """
        header = bounds_for_resource(
            QS_FAILURE_FIXTURE,
            "com.android.systemui:id/split_shade_status_bar",
        )
        date = bounds_for_resource(QS_FAILURE_FIXTURE, "com.android.systemui:id/date")
        scroll = bounds_for_resource(
            QS_FAILURE_FIXTURE,
            "com.android.systemui:id/expanded_qs_scroll_view",
        )
        pager = bounds_for_resource(QS_FAILURE_FIXTURE, "com.android.systemui:id/qs_pager")
        tile = bounds_for_resource(
            QS_FAILURE_FIXTURE,
            "com.android.systemui:id/qs_tile_large",
        )
        self.assertEqual(header, (0, 0, 1600, 144))
        self.assertEqual(date, (245, 0, 757, 119))
        self.assertEqual(scroll, (0, 144, 1600, 660))
        self.assertEqual(pager, (64, 480, 1536, 660))
        self.assertEqual(tile, (64, 480, 1536, 756))

        clipped_height = min(tile[3], scroll[3]) - max(tile[1], scroll[1])
        target_floor_px = 48 * 4
        self.assertEqual(clipped_height, 180)
        self.assertLess(clipped_height, target_floor_px)

        compact = values(OVERLAY / "res/values-land/dimens.xml")
        self.assertEqual(compact["large_screen_shade_header_height"], "32dp")
        self.assertEqual(compact["qs_header_height"], "32dp")
        fixed_header_px = 32 * 4
        pager_offset_from_header = pager[1] - header[3]
        projected_pager_top = fixed_header_px + pager_offset_from_header
        projected_visible_height = min(tile[3], scroll[3]) - projected_pager_top
        self.assertGreaterEqual(fixed_header_px, date[3])
        self.assertEqual(projected_visible_height, 196)
        self.assertGreaterEqual(projected_visible_height, target_floor_px)

    def test_intermediate_landscape_keeps_compact_header_and_restores_notifications(
        self,
    ) -> None:
        parsed = values(OVERLAY / "res/values-h300dp-land/dimens.xml")
        self.assertEqual(parsed["large_screen_shade_header_height"], "32sp")
        self.assertEqual(parsed["qs_header_height"], "32sp")
        self.assertEqual(parsed["new_qs_header_non_clickable_element_height"], "32sp")
        self.assertEqual(
            parsed["qs_header_system_icons_area_height"],
            "0dp",
        )
        self.assertEqual(parsed["qs_brightness_margin_top"], "0dp")
        self.assertEqual(parsed["qs_panel_padding_top"], "4dp")
        self.assertEqual(parsed["meomeo_qs_compact_top_spacing"], "4dp")
        self.assertEqual(parsed["meomeo_qs_compact_section_spacing"], "4dp")
        self.assertEqual(parsed["overlay_qs_layout_brightness_thumb_height"], "48dp")
        self.assertEqual(parsed["notification_panel_margin_bottom"], "32dp")
        self.assertEqual(parsed["notification_section_header_height"], "48dp")
        self.assertEqual(parsed["notification_shelf_height"], "48dp")

    def test_regular_landscape_header_restores_aosp_spacing_at_h400(self) -> None:
        parsed = values(OVERLAY / "res/values-h400dp-land/dimens.xml")
        self.assertEqual(parsed["large_screen_shade_header_height"], "32sp")
        self.assertEqual(parsed["qs_header_height"], "32sp")
        self.assertEqual(parsed["new_qs_header_non_clickable_element_height"], "24sp")
        self.assertEqual(
            parsed["qs_header_system_icons_area_height"],
            "@*android:dimen/quick_qs_offset_height",
        )
        self.assertEqual(parsed["qs_brightness_margin_top"], "8dp")
        self.assertEqual(
            parsed["qs_panel_padding_top"],
            "8dp",
        )
        self.assertEqual(parsed["meomeo_qs_compact_top_spacing"], "0dp")
        self.assertEqual(parsed["meomeo_qs_compact_section_spacing"], "16dp")
        self.assertEqual(parsed["overlay_qs_layout_brightness_thumb_height"], "52dp")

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
        """Model the notification height qualifiers used by the overlay.

        Android keeps values-land in the candidate set for every landscape
        height.  The h>=300dp file therefore has to override the compact
        notification values explicitly; absence would leak the compact policy
        into regular landscape.
        """
        compact = values(OVERLAY / "res/values-land/dimens.xml")
        intermediate = values(OVERLAY / "res/values-h300dp-land/dimens.xml")

        def selected(height_dp: int) -> dict[str, str]:
            return intermediate if height_dp >= 300 else compact

        compact_selected = selected(225)
        regular_selected = selected(300)
        self.assertEqual(compact_selected["notification_panel_margin_bottom"], "0dp")
        self.assertEqual(compact_selected["notification_section_header_height"], "0dp")
        self.assertEqual(compact_selected["notification_shelf_height"], "48dp")
        self.assertEqual(regular_selected["notification_panel_margin_bottom"], "32dp")
        self.assertEqual(regular_selected["notification_section_header_height"], "48dp")
        self.assertEqual(regular_selected["notification_shelf_height"], "48dp")

    def test_landscape_qualifier_selects_compact_or_regular_header_policy(
        self,
    ) -> None:
        """Keep the intended first-target budget in short landscape profiles.

        The actual 400x225dp profile gets a fixed 32dp parent header and 4dp
        compact spacing before the first control and between brightness and
        tiles. The date/system-icon content remains 32sp. The notification
        budget changes at h300dp, while the regular non-interactive QS header
        gaps return only at h400dp. This models Android's independent
        per-resource qualifier selection rather than treating the files as one
        monolithic profile.
        """
        compact = values(OVERLAY / "res/values-land/dimens.xml")
        intermediate = values(OVERLAY / "res/values-h300dp-land/dimens.xml")
        regular = values(OVERLAY / "res/values-h400dp-land/dimens.xml")

        def selected(height_dp: int) -> dict[str, str]:
            if height_dp >= 400:
                return regular
            if height_dp >= 300:
                return intermediate
            return compact

        short_selected = selected(225)
        self.assertEqual(short_selected["large_screen_shade_header_height"], "32dp")
        self.assertEqual(short_selected["qs_header_height"], "32dp")
        self.assertEqual(
            short_selected["new_qs_header_non_clickable_element_height"], "32sp"
        )
        self.assertEqual(short_selected["qs_header_system_icons_area_height"], "0dp")
        self.assertEqual(short_selected["qs_brightness_margin_top"], "0dp")
        self.assertEqual(short_selected["qs_panel_padding_top"], "4dp")
        self.assertEqual(short_selected["meomeo_qs_compact_top_spacing"], "4dp")
        self.assertEqual(short_selected["meomeo_qs_compact_section_spacing"], "4dp")
        self.assertEqual(short_selected["overlay_qs_layout_brightness_thumb_height"], "48dp")

        for height_dp in (337, 399):
            selected_values = selected(height_dp)
            self.assertEqual(
                selected_values["large_screen_shade_header_height"], "32sp"
            )
            self.assertEqual(selected_values["qs_header_height"], "32sp")
            self.assertEqual(
                selected_values["new_qs_header_non_clickable_element_height"],
                "32sp",
            )
            self.assertEqual(
                selected_values["qs_header_system_icons_area_height"], "0dp"
            )
            self.assertEqual(selected_values["qs_brightness_margin_top"], "0dp")
            self.assertEqual(selected_values["qs_panel_padding_top"], "4dp")
            self.assertEqual(selected_values["meomeo_qs_compact_top_spacing"], "4dp")
            self.assertEqual(selected_values["meomeo_qs_compact_section_spacing"], "4dp")
            self.assertEqual(selected_values["overlay_qs_layout_brightness_thumb_height"], "48dp")

        regular_selected = selected(400)
        self.assertEqual(
            regular_selected["new_qs_header_non_clickable_element_height"], "24sp"
        )
        self.assertEqual(
            regular_selected["qs_header_system_icons_area_height"],
            "@*android:dimen/quick_qs_offset_height",
        )
        self.assertEqual(regular_selected["qs_brightness_margin_top"], "8dp")
        self.assertEqual(
            regular_selected["qs_panel_padding_top"],
            "8dp",
        )
        self.assertEqual(regular_selected["meomeo_qs_compact_top_spacing"], "0dp")
        self.assertEqual(regular_selected["meomeo_qs_compact_section_spacing"], "16dp")
        self.assertEqual(regular_selected["overlay_qs_layout_brightness_thumb_height"], "52dp")

    def test_landscape_width_policy_is_explicit_for_each_qualifier(self) -> None:
        compact = values(OVERLAY / "res/values-land/config.xml")
        regular = values(OVERLAY / "res/values-h300dp-land/config.xml")
        tablet = values(OVERLAY / "res/values-sw600dp-land/config.xml")
        wide_tablet = values(OVERLAY / "res/values-sw720dp-land/config.xml")
        self.assertEqual(compact["config_skinnyNotifsInLandscape"], "false")
        self.assertEqual(regular["config_skinnyNotifsInLandscape"], "true")
        self.assertEqual(tablet["config_skinnyNotifsInLandscape"], "false")
        self.assertEqual(wide_tablet["config_skinnyNotifsInLandscape"], "false")

    def test_landscape_scroll_policy_is_explicit_for_each_qualifier(self) -> None:
        compact = values(OVERLAY / "res/values-land/config.xml")
        regular = values(OVERLAY / "res/values-h300dp-land/config.xml")
        tablet = values(OVERLAY / "res/values-sw600dp-land/config.xml")
        wide_tablet = values(OVERLAY / "res/values-sw720dp-land/config.xml")
        self.assertEqual(compact["config_compact_notification_scroll"], "true")
        self.assertEqual(regular["config_compact_notification_scroll"], "false")
        self.assertEqual(tablet["config_compact_notification_scroll"], "false")
        self.assertEqual(wide_tablet["config_compact_notification_scroll"], "false")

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

    def test_compact_notification_budget_uses_actual_row_and_shelf_requirement(self) -> None:
        """Model the measured row-plus-shelf budget that triggers scroll mode.

        These are physical pixels from the host055 1600x900, 640dpi,
        fontScale=2 dump: ``mStackEndHeight=229``, the first row's actual
        ``minHeight=406``, the 48dp shelf is 192px, and AOSP's 2dp
        ``notification_divider_height`` is 8px.  The assertion uses the same
        budget as the native policy and deliberately avoids a guessed first
        row offset or a fabricated NSSL bottom coordinate.
        """
        stack_end_height = 229
        first_row_minimum_height = 406
        shelf_height = 48 * 4
        divider_height = 2 * 4
        required_height = first_row_minimum_height + shelf_height + divider_height
        self.assertLess(stack_end_height, required_height)
        self.assertEqual(required_height, 606)
        self.assertEqual(values(OVERLAY / "res/values-land/config.xml")["config_compact_notification_scroll"], "true")

    def test_validator_owns_the_same_height_contract(self) -> None:
        spec = importlib.util.spec_from_file_location("validate_overlay", VALIDATOR)
        self.assertIsNotNone(spec)
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        module.validate_compact_height_policy(OVERLAY)
        module.validate_compact_notification_width_policy(OVERLAY)
        module.validate_compact_notification_scroll_policy(OVERLAY)


if __name__ == "__main__":
    unittest.main()
