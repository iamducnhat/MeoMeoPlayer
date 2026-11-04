from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-footer-accessibility.patch"
HELPER = ROOT / "GuestOS/systemui/apply-compact-qs-footer-patch.py"
VALIDATOR = ROOT / "GuestOS/systemui/validate-compact-qs-footer.py"
PROVENANCE = ROOT / "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs-footer-accessibility.json"
FIXTURE = ROOT / "Tests/GuestOS/fixtures/systemui-qs-v15-640-geometry.json"
QUALIFIER_FIXTURE = ROOT / "Tests/GuestOS/fixtures/systemui-r4-footer-qualifiers"
OVERLAY = ROOT / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages/SystemUI/res"
SOURCE_MATERIAL = Path(
    os.environ.get(
        "MEOMEO_V15_SOURCE_MATERIAL",
        "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/QA/mumu-improvements-20261030/source-materials/v15-actual-capture/source/frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt",
    )
)


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def values(path: Path) -> dict[str, str]:
    root = ET.parse(path).getroot()
    return {
        child.attrib["name"]: "" if child.text is None else " ".join(child.text.split())
        for child in root
        if child.attrib.get("name")
    }


def bounds_for_resource(path: Path, resource_id: str) -> tuple[int, int, int, int]:
    root = ET.parse(path)
    for node in root.iter("node"):
        if node.attrib.get("resource-id") != resource_id:
            continue
        left_top, right_bottom = node.attrib["bounds"].split("][")
        left, top = (int(value) for value in left_top[1:].split(","))
        right, bottom = (int(value) for value in right_bottom[:-1].split(","))
        return left, top, right, bottom
    raise AssertionError(f"fixture is missing {resource_id}")


def bounds_from_node(node: ET.Element) -> tuple[int, int, int, int]:
    left_top, right_bottom = node.attrib["bounds"].split("][")
    left, top = (int(value) for value in left_top[1:].split(","))
    right, bottom = (int(value) for value in right_bottom[:-1].split(","))
    return left, top, right, bottom


def rectangle_intersection_area(
    first: tuple[int, int, int, int], second: tuple[int, int, int, int]
) -> int:
    left = max(first[0], second[0])
    top = max(first[1], second[1])
    right = min(first[2], second[2])
    bottom = min(first[3], second[3])
    return max(0, right - left) * max(0, bottom - top)


def load_helper():
    spec = importlib.util.spec_from_file_location("systemui_compact_qs_footer_patch", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the compact QS footer helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_validator():
    spec = importlib.util.spec_from_file_location("systemui_compact_qs_footer_validator", VALIDATOR)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the compact QS footer validator")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SystemUICompactQSFooterPatchTests(unittest.TestCase):
    def test_patch_is_pinned_to_footer_rows_and_preserves_native_contract(self) -> None:
        helper = load_helper()
        self.assertEqual(sha256(PATCH), helper.PATCH_SHA256)
        text = PATCH.read_text(encoding="utf-8")
        paths = re.findall(r"^diff --git a/(.+?) b/(.+?)$", text, re.MULTILINE)
        self.assertEqual(
            paths,
            [
                (
                    "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt",
                    "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt",
                )
            ],
        )
        self.assertEqual(
            sum(line[1:].strip() == ".fillMaxWidth()" for line in text.splitlines() if line.startswith("+") and not line.startswith("+++")),
            2,
        )
        self.assertNotIn("-            maxLines = 1", text)
        self.assertNotIn("-                overflow = TextOverflow.Ellipsis", text)
        self.assertNotIn("quickstep", text.lower())
        self.assertNotIn("recents", text.lower())
        self.assertNotIn("launcher", text.lower())
        if SOURCE_MATERIAL.is_file():
            source_text = SOURCE_MATERIAL.read_text(encoding="utf-8")
            self.assertGreaterEqual(source_text.count("maxLines = 1"), 2)
            self.assertGreaterEqual(source_text.count("TextOverflow.Ellipsis"), 2)
            self.assertIn("transition.AnimatedContent", source_text)

    def test_patch_applies_cleanly_to_captured_v15_postimage(self) -> None:
        helper = load_helper()
        source = SOURCE_MATERIAL
        if not source.is_file():
            self.skipTest(f"V15 source material is unavailable: {source}")
        self.assertEqual(sha256(source), helper.SOURCE_BEFORE_SHA256)
        with tempfile.TemporaryDirectory(prefix="meomeo-qs-footer-patch-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            target = project / "packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt"
            target.parent.mkdir(parents=True)
            target.write_bytes(source.read_bytes())
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.name", "SystemUI test"], check=True)
            subprocess.run(["git", "-C", str(project), "add", str(target.relative_to(project))], check=True)
            subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "v15 fixture"], check=True)
            subprocess.run(["git", "-C", str(project), "apply", "--check", "-p3", str(PATCH)], check=True)
            subprocess.run(["git", "-C", str(project), "apply", "-p3", str(PATCH)], check=True)
            self.assertEqual(sha256(target), helper.SOURCE_AFTER_SHA256)

    def test_helper_applies_and_resumes_exact_footer_fixture(self) -> None:
        helper = load_helper()
        source = SOURCE_MATERIAL
        if not source.is_file():
            self.skipTest(f"V15 source material is unavailable: {source}")
        with tempfile.TemporaryDirectory(prefix="meomeo-qs-footer-helper-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            target = project / "packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt"
            target.parent.mkdir(parents=True)
            target.write_bytes(source.read_bytes())
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.name", "SystemUI test"], check=True)
            subprocess.run(["git", "-C", str(project), "add", str(target.relative_to(project))], check=True)
            subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "v15 footer fixture"], check=True)
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = subprocess.check_output(
                    ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
                ).strip()
                report = root / "footer-receipt.json"
                first = helper.apply_patch(root, report, PATCH)
                second = helper.apply_patch(root, report, PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
            self.assertEqual(first["status"], "applied")
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(sha256(target), helper.SOURCE_AFTER_SHA256)
            self.assertFalse(second["runtime_verified"])

    def test_compact_overlay_reclaims_label_padding_and_restores_regular_profiles(self) -> None:
        compact = values(OVERLAY / "values-land/dimens.xml")
        intermediate = values(OVERLAY / "values-h300dp-land/dimens.xml")
        regular = values(OVERLAY / "values-h400dp-land/dimens.xml")
        self.assertEqual(compact["qs_footer_padding"], "8dp")
        self.assertEqual(intermediate["qs_footer_padding"], "20dp")
        self.assertEqual(regular["qs_footer_padding"], "20dp")
        self.assertEqual(compact["overlay_qs_layout_brightness_thumb_height"], "48dp")
        self.assertEqual(values(OVERLAY / "values/dimens.xml")["notification_min_interaction_height"], "48dp")

    def test_aosp_footer_validator_preserves_base_and_landscape_qualifiers(self) -> None:
        validator = load_validator()
        validator.validate_aosp_footer_resources(QUALIFIER_FIXTURE)

        base = validator.parse_values(QUALIFIER_FIXTURE / "values/dimens.xml")
        landscape = validator.parse_values(QUALIFIER_FIXTURE / "values-land/dimens.xml")
        self.assertEqual(base["qs_footer_padding"], "20dp")
        self.assertEqual(landscape["qs_footer_padding"], "14dp")

        # This is the failure mode from the cloud run: flattening qualified
        # resources in path order lets values-land overwrite the base value.
        flattened: dict[str, str] = {}
        for path in sorted(QUALIFIER_FIXTURE.rglob("*.xml")):
            flattened.update(validator.parse_values(path))
        self.assertEqual(flattened["qs_footer_padding"], "14dp")
        self.assertNotEqual(flattened["qs_footer_padding"], base["qs_footer_padding"])

    def test_v15_640_geometry_retains_native_touch_floors_and_records_clipping(self) -> None:
        fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))
        density = fixture["configuration"]["density_dpi"] / 160
        bounds = fixture["bounds_px"]
        self.assertEqual(bounds["brightness_slider"][3] - bounds["brightness_slider"][1], 192)
        self.assertEqual((bounds["brightness_slider"][3] - bounds["brightness_slider"][1]) / density, 48)
        for name in ("settings_action", "power_action"):
            value = bounds[name]
            self.assertEqual((value[3] - value[1]) / density, 48)
        pager = bounds["qs_pager_viewport"]
        tile = bounds["first_large_tile_raw"]
        visible = min(tile[3], pager[3]) - max(tile[1], pager[1])
        self.assertEqual(visible / density, 49)
        self.assertEqual((tile[3] - tile[1]) / density, 57)
        self.assertEqual(bounds["footer_root"][1], pager[3])
        self.assertEqual(fixture["evidence"]["footer_observation"].startswith("Multiple"), True)

    def test_actual_v15_capture_matches_geometry_fixture_when_available(self) -> None:
        fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))
        png = Path(fixture["evidence"]["png_path"])
        xml = Path(fixture["evidence"]["xml_path"])
        if not png.is_file() or not xml.is_file():
            self.skipTest("authoritative V15 PNG/XML are unavailable in this checkout")
        self.assertEqual(sha256(png), fixture["evidence"]["png_sha256"])
        self.assertEqual(sha256(xml), fixture["evidence"]["xml_sha256"])
        self.assertEqual(bounds_for_resource(xml, "com.android.systemui:id/brightness_slider"), tuple(fixture["bounds_px"]["brightness_slider"]))
        self.assertEqual(bounds_for_resource(xml, "com.android.systemui:id/qs_pager"), tuple(fixture["bounds_px"]["qs_pager_viewport"]))
        self.assertEqual(bounds_for_resource(xml, "com.android.systemui:id/qs_footer_actions"), tuple(fixture["bounds_px"]["footer_root"]))
        self.assertEqual(bounds_for_resource(xml, "com.android.systemui:id/brightness_slider"), (64, 232, 1536, 424))

        # Numeric tile bounds cannot see Compose/notification pixels painted
        # over a footer label. The captured accessibility tree does expose
        # those ImageView bounds, so keep this pre-fix overlap as an explicit
        # visual predicate until a post-patch runtime capture can prove it is
        # gone.
        visual = fixture["visual_predicate"]
        text_bounds = tuple(fixture["bounds_px"]["active_service_text"])
        active_button = tuple(fixture["bounds_px"]["active_service_button"])
        image_bounds = [
            bounds_from_node(node)
            for node in ET.parse(xml).iter("node")
            if node.attrib.get("class") == "android.widget.ImageView"
            and node.attrib.get("content-desc")
            and rectangle_intersection_area(bounds_from_node(node), active_button) > 0
        ]
        self.assertEqual(image_bounds, [tuple(bounds) for bounds in visual["notification_image_bounds"]])
        self.assertEqual(
            sum(rectangle_intersection_area(bounds, active_button) > 0 for bounds in image_bounds),
            visual["images_inside_active_service_button"],
        )
        text_overlaps = [rectangle_intersection_area(bounds, text_bounds) for bounds in image_bounds]
        self.assertEqual(sum(area > 0 for area in text_overlaps), visual["images_intersecting_active_service_text"])
        self.assertGreaterEqual(max(text_overlaps), visual["minimum_intersection_area_px"])

    def test_provenance_is_source_only_and_excludes_navigation(self) -> None:
        helper = load_helper()
        value = json.loads(PROVENANCE.read_text(encoding="utf-8"))
        self.assertEqual(value["patch"]["sha256"], helper.PATCH_SHA256)
        self.assertEqual(value["helper"]["sha256"], sha256(HELPER))
        self.assertEqual(value["validator"]["sha256"], sha256(VALIDATOR))
        self.assertFalse(value["runtime_verified"])
        self.assertFalse(value["layout_contract"]["font_scale_clamped"])
        self.assertFalse(value["layout_contract"]["navigation_touched"])
        self.assertEqual(value["layout_contract"]["footer_action_button_dp"], 48)
        self.assertEqual(value["v15_actual_evidence"]["xml_sha256"], json.loads(FIXTURE.read_text())["evidence"]["xml_sha256"])

    def test_validator_passes_static_contract(self) -> None:
        subprocess.run(["python3", str(VALIDATOR)], check=True, stdout=subprocess.PIPE, text=True)


if __name__ == "__main__":
    unittest.main()
