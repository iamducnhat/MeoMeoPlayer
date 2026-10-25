#!/usr/bin/env python3
"""Source contract for the Root consent dialog's compact accessibility layout.

The Android view hierarchy needs the platform toolchain and a real display to
measure pixels. These focused checks protect the layout boundary that makes
the high-density/font-scale case usable: details scroll independently and the
native decision targets remain in a fixed footer.
"""

from __future__ import annotations

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
CONSENT_ACTIVITY = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager"
    / "src/dev/meomeoplayer/root/ConsentActivity.java"
)


def consent_source() -> str:
    return CONSENT_ACTIVITY.read_text(encoding="utf-8")


def method_source(source: str, signature: str, next_signature: str) -> str:
    start = source.index(signature)
    end = source.index(next_signature, start)
    return source[start:end]


class RootConsentAccessibilityTests(unittest.TestCase):
    def test_details_scroll_and_native_actions_are_separate(self) -> None:
        source = consent_source()
        method = method_source(
            source,
            "    private View buildConsentContent(",
            "    private boolean isCompactConsentLayout()",
        )
        scroll_add = method.index("shell.addView(scroll")
        action_add = method.index("shell.addView(actions")
        self.assertLess(scroll_add, action_add)
        self.assertIn("new LinearLayout.LayoutParams(\n                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)", method)
        self.assertNotIn("content.addView(actions", method)
        self.assertIn("decision footer outside the details ScrollView", method)
        self.assertIn("actions.setPaddingRelative(edgeInset", method)

    def test_large_text_keeps_real_scale_and_compact_hierarchy(self) -> None:
        source = consent_source()
        compact = method_source(
            source,
            "    private boolean isCompactConsentLayout()",
            "    private float consentWidthDp()",
        )
        self.assertIn("fontScale >= 1.7f", compact)
        self.assertNotIn("Math.min", compact)
        self.assertIn("setTextSize(isCompactConsentLayout() ? 12 : 14)", source)
        self.assertIn("text(\"Root access request\", compact ? 16 : 20", source)
        self.assertIn("text(caller.label, compact ? 16 : 20", source)

    def test_narrow_window_uses_adaptive_insets_and_48dp_targets(self) -> None:
        source = consent_source()
        inset = method_source(
            source,
            "    private int consentEdgeInset()",
            "    /**\n     * A horizontal icon/text row",
        )
        self.assertIn("widthDp < 280f", inset)
        self.assertIn("return dp(12)", inset)
        self.assertIn("return dp(16)", inset)
        self.assertIn("button.setMinHeight(dp(48));", source)
        self.assertIn("button.setMinWidth(dp(48));", source)
        self.assertIn("setMaxHeight(contentHeight)", source)


if __name__ == "__main__":
    unittest.main()
