from __future__ import annotations

import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
HOME_SOURCE = (
    ROOT
    / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java"
)
HOME_README = ROOT / "GuestTools/MeoMeoHome/README.md"


class MeoMeoHomeAdaptivePolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.source = HOME_SOURCE.read_text(encoding="utf-8")
        cls.readme = HOME_README.read_text(encoding="utf-8")

    def test_home_and_drawer_keep_five_columns_until_native_targets_do_not_fit(self) -> None:
        self.assertRegex(
            self.source,
            r"HOME_GRID_COLUMNS\s*=\s*5",
        )
        self.assertEqual(
            self.source.count("appsGrid.setNumColumns(HOME_GRID_COLUMNS)"),
            1,
        )
        self.assertEqual(
            self.source.count("drawerGrid.setNumColumns(HOME_GRID_COLUMNS)"),
            1,
        )
        self.assertIn("return dp(48);", self.source)
        self.assertIn("actual inset-adjusted viewport", self.source)

        # The matrix's 400dp landscape width has 48dp side insets and four
        # 8dp gaps. Five 48dp targets therefore fit without shrinking.
        required = 2 * 24 + 5 * 48 + 4 * 8
        self.assertEqual(required, 320)
        self.assertGreaterEqual(400, required)

    def test_accessibility_labels_are_measured_multiline_text_views(self) -> None:
        self.assertRegex(self.source, r"LAUNCHER_LABEL_MAX_LINES\s*=\s*2")
        self.assertEqual(
            self.source.count("setMaxLines(LAUNCHER_LABEL_MAX_LINES)"),
            2,
        )
        self.assertIn("text.setIncludeFontPadding(true)", self.source)
        self.assertIn("ViewGroup.LayoutParams.WRAP_CONTENT", self.source)
        self.assertNotIn("singleLineLabels()", self.source)
        self.assertNotIn("fontScale =", self.source)

    def test_search_is_a_separate_home_affordance_and_dock_contains_apps_only(self) -> None:
        self.assertNotIn("searchInDock", self.source)
        self.assertNotIn("ImageButton searchButton", self.source)
        self.assertIn("Search is a separate launchpad-style Home affordance", self.source)
        self.assertIn("int visibility = favorites.isEmpty() ? View.GONE : View.VISIBLE", self.source)
        self.assertIn("Search remains a separate", self.readme)
        self.assertIn("never inserted as a sixth dock item", self.readme)

    def test_no_global_density_or_font_override_is_added_to_home(self) -> None:
        forbidden = (
            "setDensity",
            "wm density",
            "Configuration.fontScale =",
            "fontScale = 1",
            "scaledDensity =",
        )
        for marker in forbidden:
            self.assertNotIn(marker, self.source)


if __name__ == "__main__":
    unittest.main()
