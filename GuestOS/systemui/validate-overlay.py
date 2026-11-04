#!/usr/bin/env python3
"""Validate MeoMeoPlayer's SystemUI overlay against a pinned AOSP checkout.

This is a source-contract check. It proves resource/aconfig names are real in
the selected AOSP checkout; it does not claim that an image was built or booted.
"""

from __future__ import annotations

import argparse
import re
import xml.etree.ElementTree as ET
from pathlib import Path


RESOURCE_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
FLAG_NAME = re.compile(r'\bname:\s*"([^"]+)"')


def fail(message: str) -> None:
    raise SystemExit(f"validate-systemui-overlay: error: {message}")


def resource_names(root: Path) -> set[str]:
    names: set[str] = set()
    for path in sorted(root.rglob("*.xml")):
        try:
            tree = ET.parse(path)
        except ET.ParseError as exc:
            fail(f"invalid XML in {path}: {exc}")
        for child in tree.getroot():
            name = child.attrib.get("name")
            if name and RESOURCE_NAME.fullmatch(name):
                names.add(name)
    return names


def overlay_resource_names(root: Path) -> set[str]:
    names: set[str] = set()
    for path in sorted(root.rglob("*.xml")):
        try:
            tree = ET.parse(path)
        except ET.ParseError as exc:
            fail(f"invalid XML in {path}: {exc}")
        for child in tree.getroot():
            name = child.attrib.get("name")
            if not name:
                continue
            if not RESOURCE_NAME.fullmatch(name):
                fail(f"invalid resource name {name!r} in {path}")
            names.add(name)
    return names


def parse_values(path: Path) -> dict[str, str]:
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as exc:
        fail(f"invalid XML in {path}: {exc}")
    if root.tag != "resources":
        fail(f"{path} does not have a resources root")

    values: dict[str, str] = {}
    for child in root:
        name = child.attrib.get("name")
        if not name:
            continue
        text = "" if child.text is None else " ".join(child.text.split())
        values[name] = text
    return values


def validate_compact_height_policy(overlay: Path) -> None:
    """Keep the short logical-height profile explicit and reversible.

    Landscape Android 16 enables the large-screen shade header.  At h<300dp
    the product uses fixed 32dp non-interactive parent header slots and keeps
    the date/system-icon content at 32sp.  This prevents a font-scale-2 24sp
    parent from consuming the first tile's target budget on a 400x225dp
    surface while preserving the user's font scale.  The measured source
    contract leaves a 48dp target floor; actual pixel bounds remain a runtime
    gate.  At h300dp-h400dp it keeps the same compact gaps with the regular
    32sp header slot.  At h>=400dp the more-specific landscape qualifier
    restores the Android 16 r4 non-interactive header spacing and padding.
    Notification geometry has a separate h300dp threshold and is restored
    there.  This is a source contract only; it does not prove a rendered shade
    or a successful scroll gesture.
    """

    base = overlay / "res/values/dimens.xml"
    compact = overlay / "res/values-land/dimens.xml"
    intermediate = overlay / "res/values-h300dp-land/dimens.xml"
    regular_header = overlay / "res/values-h400dp-land/dimens.xml"
    regular_portrait = overlay / "res/values-h300dp/dimens.xml"
    if (
        not base.is_file()
        or not compact.is_file()
        or not intermediate.is_file()
        or not regular_header.is_file()
        or not regular_portrait.is_file()
    ):
        fail(
            "compact height policy requires values/dimens.xml, "
            "values-land/dimens.xml, values-h300dp-land/dimens.xml, "
            "values-h400dp-land/dimens.xml, and values-h300dp/dimens.xml"
        )

    base_values = parse_values(base)
    compact_values = parse_values(compact)
    intermediate_values = parse_values(intermediate)
    regular_header_values = parse_values(regular_header)
    regular_portrait_values = parse_values(regular_portrait)
    short_header_expected = {
        "large_screen_shade_header_height": "32dp",
        "qs_header_height": "32dp",
        "new_qs_header_non_clickable_element_height": "32sp",
        "qs_header_system_icons_area_height": "0dp",
        "qs_brightness_margin_top": "0dp",
        "qs_panel_padding_top": "4dp",
        "meomeo_qs_compact_top_spacing": "4dp",
        "meomeo_qs_compact_section_spacing": "4dp",
        "overlay_qs_layout_brightness_thumb_height": "48dp",
    }
    intermediate_header_expected = {
        "large_screen_shade_header_height": "32sp",
        "qs_header_height": "32sp",
        "new_qs_header_non_clickable_element_height": "32sp",
        "qs_header_system_icons_area_height": "0dp",
        "qs_brightness_margin_top": "0dp",
        "qs_panel_padding_top": "4dp",
        "meomeo_qs_compact_top_spacing": "4dp",
        "meomeo_qs_compact_section_spacing": "4dp",
        "overlay_qs_layout_brightness_thumb_height": "48dp",
    }
    compact_notification_expected = {
        "notification_panel_margin_bottom": "0dp",
        "notification_section_header_height": "0dp",
        # Keep the notification shelf as a 48dp overflow/accessibility
        # affordance.  Compactness must not be achieved by shrinking it.
        "notification_shelf_height": "48dp",
    }
    regular_header_expected = {
        # Keep the header allocation font-scale aware in all landscape
        # qualifiers.  h400dp-land restores the non-interactive gaps only
        # once the viewport is tall enough for the first target.
        "large_screen_shade_header_height": "32sp",
        "qs_header_height": "32sp",
        "new_qs_header_non_clickable_element_height": "24sp",
        "qs_header_system_icons_area_height": "@*android:dimen/quick_qs_offset_height",
        "qs_brightness_margin_top": "8dp",
        # The target's values-land resource resolves qqs_layout_margin_top to
        # 8dp for phone landscape.  Keep the resolved value literal in the
        # vendor RRO; a cross-package reference can link but fail at runtime.
        "qs_panel_padding_top": "8dp",
        "meomeo_qs_compact_top_spacing": "0dp",
        "meomeo_qs_compact_section_spacing": "16dp",
        "overlay_qs_layout_brightness_thumb_height": "52dp",
    }
    regular_notification_expected = {
        # values-land is still a parent qualifier for regular landscape, so
        # these r4 values must be restated in values-h300dp-land explicitly.
        "notification_panel_margin_bottom": "32dp",
        "notification_section_header_height": "48dp",
        "notification_shelf_height": "48dp",
    }
    regular_portrait_expected = {
        # The overlay is compiled as an RRO.  status_bar_height belongs to
        # framework-res, so the explicit framework namespace is required for
        # aapt2 to resolve this reference in the generated RRO package.
        "qs_header_height": "@*android:dimen/status_bar_height",
        "new_qs_header_non_clickable_element_height": "24sp",
        "qs_header_system_icons_area_height": "@*android:dimen/quick_qs_offset_height",
        "qs_brightness_margin_top": "8dp",
    }
    for name, expected in short_header_expected.items():
        if compact_values.get(name) != expected:
            fail(
                f"compact landscape h<300dp value {name}={compact_values.get(name)!r}; "
                f"expected {expected!r}"
            )
    for name, expected in intermediate_header_expected.items():
        if intermediate_values.get(name) != expected:
            fail(
                f"intermediate landscape h300dp-h400dp value "
                f"{name}={intermediate_values.get(name)!r}; expected {expected!r}"
            )
    for name, expected in compact_notification_expected.items():
        if compact_values.get(name) != expected:
            fail(
                f"compact landscape h<300dp value {name}={compact_values.get(name)!r}; "
                f"expected {expected!r}"
            )
    for name, expected in regular_header_expected.items():
        if regular_header_values.get(name) != expected:
            fail(
                f"regular landscape h>=400dp value {name}="
                f"{regular_header_values.get(name)!r}; expected {expected!r}"
            )
    for name, expected in regular_notification_expected.items():
        if intermediate_values.get(name) != expected:
            fail(
                f"regular notification h>=300dp value {name}="
                f"{intermediate_values.get(name)!r}; expected {expected!r}"
            )
    for name, expected in regular_portrait_expected.items():
        if regular_portrait_values.get(name) != expected:
            fail(
                f"regular portrait h>=300dp value {name}="
                f"{regular_portrait_values.get(name)!r}; expected {expected!r}"
            )

    # These are the interaction bounds that must not be traded for compactness.
    if base_values.get("notification_min_interaction_height") != "48dp":
        fail("compact profile must retain the 48dp notification interaction target")
    if base_values.get("volume_dialog_tap_target_size") != "48dp":
        fail("compact profile must retain the 48dp volume interaction target")


def validate_compact_notification_width_policy(overlay: Path) -> None:
    """Keep the documented landscape width policy explicit per qualifier.

    Android's ``config_skinnyNotifsInLandscape`` is a source-level policy
    switch consumed by ``NotificationStackScrollLayout``.  The compact
    emulator profile must turn the skinny notification column off so the
    stack can use the full landscape width.  The regular-height and tablet
    qualifiers are written explicitly as well: a more-specific qualifier
    must not inherit the compact value accidentally, and tablet landscapes
    retain the AOSP r4 policy.

    This checks resource selection inputs only.  It does not claim that a
    rendered notification row, scrolling action, or accessibility result was
    observed at runtime.
    """

    expected = {
        "res/values-land/config.xml": "false",
        "res/values-h300dp-land/config.xml": "true",
        "res/values-sw600dp-land/config.xml": "false",
        "res/values-sw720dp-land/config.xml": "false",
    }
    for relative, expected_value in expected.items():
        path = overlay / relative
        if not path.is_file():
            fail(f"compact notification width policy is missing {path}")
        parsed = parse_values(path)
        actual = parsed.get("config_skinnyNotifsInLandscape")
        if actual != expected_value:
            fail(
                f"{relative} config_skinnyNotifsInLandscape={actual!r}; "
                f"expected {expected_value!r}"
            )


def validate_compact_notification_scroll_policy(overlay: Path) -> None:
    """Keep the bounded compact notification scroll policy qualifier-local.

    The source patch declares ``config_compact_notification_scroll`` with a
    false AOSP default.  Only the short landscape profile enables it; the
    regular-height and tablet landscape qualifiers explicitly restore false
    so a density or smallest-width change cannot inherit the compact policy.
    This validates resource selection inputs only, not a rendered scroll.
    """

    expected = {
        "res/values-land/config.xml": "true",
        "res/values-h300dp-land/config.xml": "false",
        "res/values-sw600dp-land/config.xml": "false",
        "res/values-sw720dp-land/config.xml": "false",
    }
    for relative, expected_value in expected.items():
        path = overlay / relative
        if not path.is_file():
            fail(f"compact notification scroll policy is missing {path}")
        parsed = parse_values(path)
        actual = parsed.get("config_compact_notification_scroll")
        if actual != expected_value:
            fail(
                f"{relative} config_compact_notification_scroll={actual!r}; "
                f"expected {expected_value!r}"
            )


def declared_flags(aconfig_dir: Path) -> set[str]:
    names: set[str] = set()
    for path in sorted(aconfig_dir.rglob("*.aconfig")):
        text = path.read_text(encoding="utf-8")
        names.update(FLAG_NAME.findall(text))
    return names


def validate_flag_file(path: Path, declared: set[str]) -> None:
    text = path.read_text(encoding="utf-8")
    if 'package: "com.android.systemui"' not in text:
        fail(f"{path} does not target com.android.systemui")
    names = FLAG_NAME.findall(text)
    if len(names) != 1:
        fail(f"{path} must contain exactly one flag name")
    if names[0] not in declared:
        fail(f"{path} references undeclared SystemUI flag {names[0]!r}")
    if re.search(r"\bstate:\s*ENABLED\b", text) is None:
        fail(f"{path} is not an ENABLED release value")
    if re.search(r"\bpermission:\s*READ_ONLY\b", text) is None:
        fail(f"{path} is not a READ_ONLY release value")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", type=Path, required=True)
    args = parser.parse_args()

    aosp = args.aosp_root.resolve()
    if not aosp.is_dir() or aosp.is_symlink():
        fail(f"AOSP root is not a regular directory: {aosp}")
    systemui_res = aosp / "frameworks/base/packages/SystemUI/res"
    aconfig_dir = aosp / "frameworks/base/packages/SystemUI/aconfig"
    repo_root = Path(__file__).resolve().parents[2]
    overlay = repo_root / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages/SystemUI"
    releaseflags = Path(__file__).resolve().parent / "releaseflags/bp4a/com.android.systemui"
    for required in (systemui_res, aconfig_dir, overlay, releaseflags):
        if not required.is_dir():
            fail(f"required directory is missing: {required}")

    source_resources = resource_names(systemui_res)
    overlaid_resources = overlay_resource_names(overlay / "res")
    missing_resources = sorted(overlaid_resources - source_resources)
    if missing_resources:
        fail("overlay contains resources absent from AOSP SystemUI: " + ", ".join(missing_resources))

    validate_compact_height_policy(overlay)
    validate_compact_notification_width_policy(overlay)
    validate_compact_notification_scroll_policy(overlay)

    declared = declared_flags(aconfig_dir)
    for path in sorted(releaseflags.glob("*_flag_values.textproto")):
        validate_flag_file(path, declared)

    print(f"SystemUI overlay resources: PASS ({len(overlaid_resources)} names)")
    print(
        "SystemUI compact height policy: PASS "
        "(header h<400dp / h>=400dp; notifications h<300dp / h>=300dp)"
    )
    print("SystemUI compact notification width policy: PASS (skinny=false in compact land)")
    print(f"SystemUI release flags: PASS ({len(list(releaseflags.glob('*_flag_values.textproto')))} values)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
