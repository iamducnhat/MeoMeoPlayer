#!/usr/bin/env python3
"""Source contracts for the framework adaptive-icon mask."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import re
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
GENERATOR_PATH = ROOT / "GuestOS/icons/generator/generate-framework-icon-mask.py"
CONFIG = ROOT / (
    "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/core/res/res/values/config.xml"
)
PROVENANCE = ROOT / "GuestOS/icons/framework-adaptive-mask.provenance.json"
GEOMETRY = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"
PATH_ADAPTER = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"
HOME = ROOT / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java"


def load_generator():
    specification = importlib.util.spec_from_file_location(
        "meomeo_framework_icon_mask_generator", GENERATOR_PATH
    )
    if specification is None or specification.loader is None:
        raise RuntimeError(f"could not load {GENERATOR_PATH}")
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    return module


class FrameworkAdaptiveIconMaskTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.generator = load_generator()
        cls.config_text = CONFIG.read_text(encoding="utf-8")
        cls.provenance = json.loads(PROVENANCE.read_text(encoding="utf-8"))

    def test_config_value_is_generated_from_frozen_java_geometry(self) -> None:
        generated_path, params = self.generator.generated_path()
        match = re.search(
            r'<string name="config_icon_mask"[^>]*>(.*?)</string>',
            self.config_text,
        )
        self.assertIsNotNone(match)
        self.assertEqual(generated_path, match.group(1))
        self.assertEqual(4, len(params))
        for corner in params:
            self.assertAlmostEqual(22.0, corner["corner_radius"], places=5)
            self.assertAlmostEqual(0.60, corner["effective_smoothing"], places=5)
            self.assertAlmostEqual(35.2, corner["p"], places=4)

    def test_path_uses_all_continuous_segments_and_no_old_circle_only_path(self) -> None:
        path = re.search(
            r'<string name="config_icon_mask"[^>]*>(.*?)</string>',
            self.config_text,
        ).group(1)
        self.assertEqual(8, path.count("C"))
        self.assertEqual(4, path.count("A22,22 0 0 1"))
        self.assertEqual(1, path.count("Z"))
        self.assertNotIn("C90.1503", path)
        self.assertTrue(path.startswith("M64.799999237,0 C"))

    def test_xml_has_one_icon_mask_and_other_resource_values_are_present(self) -> None:
        root = ET.fromstring(self.config_text)
        masks = [node for node in root.findall("string") if node.get("name") == "config_icon_mask"]
        self.assertEqual(1, len(masks))
        self.assertEqual(
            "false",
            next(node for node in root.findall("bool") if node.get("name") == "config_showNavigationBar").text,
        )

    def test_provenance_binds_geometry_adapter_and_home_legacy_fraction(self) -> None:
        expected = {
            "schema": "meomeoplayer.framework-adaptive-icon-mask.v1",
            "status": "source_only",
            "runtime_verified": False,
            "radius_fraction": 0.22,
        }
        for key, value in expected.items():
            self.assertEqual(value, self.provenance[key])
        self.assertAlmostEqual(0.60, self.provenance["smoothing"], places=5)
        self.assertEqual(
            hashlib.sha256(GEOMETRY.read_bytes()).hexdigest(),
            self.provenance["geometry_source"]["sha256"],
        )
        self.assertEqual(
            hashlib.sha256(PATH_ADAPTER.read_bytes()).hexdigest(),
            self.provenance["path_adapter_source"]["sha256"],
        )
        self.assertEqual(
            hashlib.sha256(HOME.read_bytes()).hexdigest(),
            self.provenance["home_legacy_mask"]["sha256"],
        )
        self.assertEqual(
            "container.setRadiusPx(size * 0.22f);",
            self.provenance["home_legacy_mask"]["anchor"],
        )
        self.assertEqual(
            self.provenance["generated_config"]["generated_path"],
            re.search(
                r'<string name="config_icon_mask"[^>]*>(.*?)</string>',
                self.config_text,
            ).group(1),
        )

    def test_geometry_is_uniform_and_arc_parameters_are_exact_source_outputs(self) -> None:
        _, params = self.generator.generated_path()
        first = params[0]
        for candidate in params[1:]:
            for key, value in first.items():
                self.assertAlmostEqual(value, candidate[key], places=6)
        self.assertAlmostEqual(22.0, first["corner_radius"], places=6)
        self.assertAlmostEqual(36.0, first["arc_measure_degrees"], places=4)
        self.assertAlmostEqual(27.0, first["angle_alpha_degrees"], places=4)
        self.assertAlmostEqual(50.0, first["budget"], places=6)


if __name__ == "__main__":
    unittest.main()
