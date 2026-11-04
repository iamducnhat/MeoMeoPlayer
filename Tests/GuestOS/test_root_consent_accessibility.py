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
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
CONSENT_ACTIVITY = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager"
    / "src/dev/meomeoplayer/root/ConsentActivity.java"
)
ROOT_MANIFEST = CONSENT_ACTIVITY.parents[4] / "AndroidManifest.xml"


def consent_source() -> str:
    return CONSENT_ACTIVITY.read_text(encoding="utf-8")


def method_source(source: str, signature: str, next_signature: str) -> str:
    start = source.index(signature)
    end = source.index(next_signature, start)
    return source[start:end]


class RootConsentAccessibilityTests(unittest.TestCase):
    def test_root_manifest_is_bumped_for_compact_consent_fix(self) -> None:
        root = ET.parse(ROOT_MANIFEST).getroot()
        android = "{http://schemas.android.com/apk/res/android}"
        self.assertEqual(root.attrib[f"{android}versionCode"], "2026102505")
        self.assertEqual(root.attrib[f"{android}versionName"], "0.5.15")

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
        self.assertIn("ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f", method)
        self.assertIn("0, ViewGroup.LayoutParams.MATCH_PARENT, 1f", method)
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
        self.assertIn('shell.setAccessibilityPaneTitle("Root access request");', source)
        self.assertIn("if (!compact) {", source)
        self.assertNotIn("text(\"Root access request\", compact ? 16 : 20", source)
        self.assertIn("text(caller.label, compact ? 16 : 20", source)

    def test_narrow_window_uses_adaptive_insets_and_48dp_targets(self) -> None:
        source = consent_source()
        inset = method_source(
            source,
            "    private int consentEdgeInset()",
            "    /**\n     * A horizontal icon/text row",
        )
        self.assertIn("widthDp < 280f", inset)
        self.assertIn("MeoMeoDesignTokens.NARROW_DIALOG_INSET_DP", inset)
        self.assertIn("MeoMeoDesignTokens.COMPACT_DIALOG_INSET_DP", inset)
        self.assertIn("button.setMinHeight(dp(MeoMeoDesignTokens.MIN_TARGET_DP));", source)
        self.assertIn("button.setMinWidth(dp(MeoMeoDesignTokens.MIN_TARGET_DP));", source)
        self.assertIn("setMaxHeight(contentHeight)", source)

    def test_short_landscape_uses_measured_two_pane_compact_layout(self) -> None:
        source = consent_source()
        self.assertIn("private boolean isShortLandscapeConsentLayout()", source)
        self.assertIn(
            "shell.setOrientation(shortLandscape\n                ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL);",
            source,
        )
        self.assertIn("0, ViewGroup.LayoutParams.MATCH_PARENT, 1f", source)
        self.assertIn("int actionWidth = actionColumnWidth();", source)
        self.assertIn("View.MeasureSpec.UNSPECIFIED", source)
        self.assertIn("addCompactLandscapeAction(actions, denyButton, true);", source)
        self.assertIn("params.topMargin = dp(4);", source)


if __name__ == "__main__":
    unittest.main()
