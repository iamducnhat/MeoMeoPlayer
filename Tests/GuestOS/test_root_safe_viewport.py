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
        listener_end = source.index("        root.addView(buildTopBar()", listener_start)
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

        self.assertIn("root.setPaddingRelative(dp(compactLayout ? 16 : 20)", child_setup)
        self.assertIn("dp(compactLayout ? 10 : 16)", child_setup)
        self.assertIn("dp(compactLayout ? 16 : 24)", child_setup)
        self.assertIn("insets.getInsets(WindowInsets.Type.statusBars())", source)
        self.assertIn("insets.getInsets(WindowInsets.Type.ime())", source)


if __name__ == "__main__":
    unittest.main()
