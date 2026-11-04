from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
OVERLAY = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/core/res"
    / "res/values/dimens.xml"
)
CORE_VALUES = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/core/res"
    / "res/values"
)
SYSTEMUI_VALUES = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages"
    / "SystemUI/res/values"
)
STATUSBAR_DIMENS = SYSTEMUI_VALUES / "statusbar-dimens.xml"
VALIDATOR = ROOT / "GuestOS/systemui/statusbar/validate-statusbar-accessibility.py"
AUDIT_FIXTURE = Path("/tmp/meomeo-aosp-r4-statusbar-audit-20261021")


def values(path: Path) -> dict[str, str]:
    root = ET.parse(path).getroot()
    return {
        child.attrib["name"]: "" if child.text is None else " ".join(child.text.split())
        for child in root
    }


class StatusBarAccessibilityPolicyTests(unittest.TestCase):
    def test_product_overlay_uses_fixed_native_dp_geometry(self) -> None:
        parsed = values(OVERLAY)
        self.assertEqual(
            parsed,
            {
                "status_bar_height_default": "24dp",
                "status_bar_icon_size_sp": "22dp",
            },
        )

    def test_product_overlay_keeps_derived_aliases_platform_owned(self) -> None:
        core_names = {
            name
            for path in CORE_VALUES.glob("*.xml")
            for name in values(path)
        }
        systemui_names = {
            name
            for path in SYSTEMUI_VALUES.glob("*.xml")
            for name in values(path)
        }
        self.assertNotIn("status_bar_height", core_names)
        self.assertNotIn("status_bar_height_portrait", core_names)
        self.assertNotIn("status_bar_height_landscape", core_names)
        self.assertNotIn("status_bar_icon_size", systemui_names)
        self.assertIn("status_bar_system_icons_height", systemui_names)
        self.assertIn("status_bar_icon_size_sp", systemui_names)
        self.assertIn("status_bar_clock_size", systemui_names)

    def test_statusbar_chrome_dimensions_are_dp(self) -> None:
        parsed = values(STATUSBAR_DIMENS)
        self.assertEqual(parsed["status_bar_system_icons_height"], "22dp")
        self.assertEqual(parsed["status_bar_icon_size_sp"], "22dp")
        self.assertEqual(parsed["status_bar_clock_size"], "14dp")
        self.assertTrue(
            all(value.endswith("dp") for value in parsed.values()),
            "collapsed status-bar chrome must not scale with fontScale",
        )

    def test_validator_resolves_resources_in_aosp_r4_source(self) -> None:
        if not AUDIT_FIXTURE.is_dir():
            self.skipTest(f"read-only AOSP audit fixture is unavailable: {AUDIT_FIXTURE}")
        with tempfile.TemporaryDirectory() as directory:
            aosp = Path(directory)
            core = aosp / "frameworks/base/core/res/res/values"
            systemui = aosp / "frameworks/base/packages/SystemUI/res/values"
            core.mkdir(parents=True)
            systemui.mkdir(parents=True)
            shutil.copy(AUDIT_FIXTURE / "core-dimens.xml", core / "dimens.xml")
            shutil.copy(AUDIT_FIXTURE / "systemui-dimens.xml", systemui / "dimens.xml")
            # A full AOSP values directory also contains valid dotted style
            # names. The validator must ignore unrelated files rather than
            # treating those names as status-bar resource errors.
            (systemui / "styles.xml").write_text(
                "<resources><style name=\"TextAppearance.Material.Widget\" /></resources>",
                encoding="utf-8",
            )

            result = subprocess.run(
                [sys.executable, str(VALIDATOR), "--aosp-root", str(aosp)],
                cwd=ROOT,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            self.assertIn("status-bar accessibility overlay: PASS", result.stdout)
            self.assertIn("AOSP r4 status-bar resource contract: PASS", result.stdout)


if __name__ == "__main__":
    unittest.main()
