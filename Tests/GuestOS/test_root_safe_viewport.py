#!/usr/bin/env python3
"""Source-level contract for the Root manager's safe scrolling viewport.

The Root manager is compiled as part of the Android product, so this focused
test does not pretend that a host Python test can measure Android pixels.  It
does protect the ownership boundary that prevents the high-density regression:
the ScrollView clips its children to system-bar/IME padding, while the child
keeps the app's own content margins.
"""

from __future__ import annotations

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
MAIN_ACTIVITY = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager"
    / "src/dev/meomeoplayer/root/MainActivity.java"
)


def build_content_source() -> str:
    source = MAIN_ACTIVITY.read_text(encoding="utf-8")
    start = source.index("    private View buildContent()")
    end = source.index("    private void styleSearchField()", start)
    return source[start:end]


class RootSafeViewportTests(unittest.TestCase):
    def test_scroll_container_clips_and_owns_system_insets(self) -> None:
        source = build_content_source()
        listener_start = source.index("        scroll.setOnApplyWindowInsetsListener")
        listener_end = source.index("        // At a short viewport with large text", listener_start)
        listener = source[listener_start:listener_end]

        self.assertIn("scroll.setClipToPadding(true);", source)
        self.assertNotIn("scroll.setClipToPadding(false);", source)
        self.assertIn("view.setPaddingRelative(0, top, 0, bottom);", listener)
        self.assertIn("return insets;", listener)
        self.assertNotIn("root.setPaddingRelative", listener)

    def test_child_keeps_internal_margins_separate_from_system_bars(self) -> None:
        source = build_content_source()
        listener_start = source.index("        scroll.setOnApplyWindowInsetsListener")
        child_setup = source[:listener_start]

        self.assertIn("root.setPaddingRelative(dp(MeoMeoDesignTokens.pageInsetDp(compactLayout))", child_setup)
        self.assertIn("dp(compactLayout ? 10 : 16)", child_setup)
        self.assertIn("dp(compactLayout ? 16 : 24)", child_setup)
        self.assertIn("insets.getInsets(WindowInsets.Type.statusBars())", source)
        self.assertIn("insets.getInsets(WindowInsets.Type.ime())", source)

    def test_compact_large_text_keeps_one_scroll_surface_and_promotes_permissions(self) -> None:
        source = build_content_source()
        self.assertEqual(source.count("new ScrollView(this)"), 1)
        self.assertIn("if (!denseLargeText) root.addView(buildTopBar());", source)
        self.assertIn("compactSearchRow.addView(appSearch, searchParams);", source)
        self.assertIn("compactSearchRow.addView(appMenu, compactMenuParams);", source)
        search = source.index("root.addView(compactSearchRow, sectionParams(8));")
        heading = source.index("root.addView(appHeader, sectionParams(8));", search)
        rows = source.index("root.addView(appsContainer, sectionParams(compactLayout ? 8 : 10));", heading)
        self.assertLess(search, heading)
        self.assertLess(heading, rows)
        self.assertNotIn("root.addView(statusCard, sectionParams(8));", source)
        self.assertIn("root.addView(statusDetailsCard, sectionParams(8));", source)
        self.assertIn("scroll.setAccessibilityPaneTitle", source)


if __name__ == "__main__":
    unittest.main()
