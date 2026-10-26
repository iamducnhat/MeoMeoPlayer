#!/usr/bin/env python3
"""Focused contracts for the Root manager's modern native guest surface.

These checks do not claim to replace a real Android/font-scale screenshot.
They protect the important boundaries that are easy to regress while the
native Views are being polished: hidden system packages stay searchable,
shared geometry remains coherent across MainActivity and ConsentActivity, the
launcher glyph is the pinned Phosphor Regular asset, and root decisions still
go through the authenticated protocol.
"""

from __future__ import annotations

import hashlib
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
MANAGER = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager"
)
MAIN = MANAGER / "src/dev/meomeoplayer/root/MainActivity.java"
CONSENT = MANAGER / "src/dev/meomeoplayer/root/ConsentActivity.java"
SHARED_UI = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui"
TOKENS = SHARED_UI / "MeoMeoDesignTokens.java"
CORNER_GEOMETRY = SHARED_UI / "MeoMeoCornerGeometry.java"
CORNER_DRAWABLE = SHARED_UI / "MeoMeoContinuousCornerDrawable.java"
BUILD_SCRIPT = ROOT / "Scripts/build-root-manager.sh"
ICON = MANAGER / "res/drawable/ic_root_foreground.xml"
REGULAR_ASSET = MANAGER / "assets-source/shield-check-regular.svg"
ASSET_DOC = MANAGER / "ASSET-SOURCES.md"


class RootManagerUiTests(unittest.TestCase):
    def test_explicit_search_reaches_hidden_system_packages(self) -> None:
        source = MAIN.read_text(encoding="utf-8")
        render = source[source.index("    private void renderApps("):source.index(
            "    private boolean matchesAppQuery(",
        )]
        # The default list remains launchable/granted only; a non-empty query
        # deliberately searches the complete installed-package catalogue.
        self.assertIn("boolean visibleByDefault = showSystemApps || app.launchable || granted;", render)
        self.assertIn("if (query.isEmpty()) {", render)
        self.assertIn("} else if (matchesSearch) {", render)
        self.assertIn("Search includes system apps", render)
        self.assertIn("Searches app names, packages, UIDs, and hidden system apps.", render)

    def test_shared_tokens_keep_native_targets_and_surfaces_coherent(self) -> None:
        tokens = TOKENS.read_text(encoding="utf-8")
        values = {
            name: int(value)
            for name, value in re.findall(r"static final int ([A-Z0-9_]+) = (\d+);", tokens)
        }
        self.assertGreaterEqual(values["MIN_TARGET_DP"], 48)
        self.assertLess(values["COMPACT_SURFACE_RADIUS_DP"], values["REGULAR_SURFACE_RADIUS_DP"])
        self.assertEqual(values["ROW_RADIUS_DP"], 18)
        self.assertEqual(values["CONTROL_RADIUS_DP"], 16)
        main = MAIN.read_text(encoding="utf-8")
        consent = CONSENT.read_text(encoding="utf-8")
        self.assertIn("MeoMeoDesignTokens.surfaceRadiusDp(compactLayout)", main)
        self.assertIn("MeoMeoDesignTokens.controlRadiusDp(compactLayout)", main)
        self.assertIn("MeoMeoDesignTokens.ROW_RADIUS_DP", main)
        self.assertIn("MeoMeoDesignTokens.controlRadiusDp(isCompactConsentLayout())", consent)
        self.assertIn("button.setMinHeight(dp(MeoMeoDesignTokens.MIN_TARGET_DP));", consent)

    def test_shared_continuous_corner_foundation_is_used_everywhere(self) -> None:
        geometry = CORNER_GEOMETRY.read_text(encoding="utf-8")
        drawable = CORNER_DRAWABLE.read_text(encoding="utf-8")
        build = BUILD_SCRIPT.read_text(encoding="utf-8")
        dialog = (MANAGER / "res/drawable/meomeo_root_dialog_background.xml").read_text(
            encoding="utf-8"
        )
        dark_dialog = (MANAGER / "res/drawable-night/meomeo_root_dialog_background.xml").read_text(
            encoding="utf-8"
        )
        self.assertIn("CONTINUOUS_SMOOTHING = 0.60f", geometry)
        self.assertIn("MeoMeoCornerPath.addContinuousRoundRect", drawable)
        self.assertIn("shared_ui_source=", build)
        self.assertIn("find \"$shared_ui_source\"", build)
        self.assertIn("MeoMeoContinuousCornerDrawable", dialog)
        self.assertIn("MeoMeoContinuousCornerDrawable", dark_dialog)
        self.assertNotIn("<corners", dialog)
        self.assertNotIn("<corners", dark_dialog)
        self.assertNotIn("GradientDrawable", MAIN.read_text(encoding="utf-8"))
        self.assertNotIn("GradientDrawable", CONSENT.read_text(encoding="utf-8"))

    def test_launcher_foreground_uses_pinned_regular_phosphor_asset(self) -> None:
        asset = REGULAR_ASSET.read_bytes()
        self.assertEqual(
            hashlib.sha256(asset).hexdigest(),
            "e0ed8d2d4c6f7c0baed041114f3ab967a400f467790b9b9ecfcfc8728fd99480",
        )
        icon = ICON.read_text(encoding="utf-8")
        docs = ASSET_DOC.read_text(encoding="utf-8")
        self.assertIn("Phosphor Icons Regular shield-check", icon)
        self.assertIn("M208,40H48A16,16", icon)
        self.assertNotIn("M208,36H48A20,20", icon)
        self.assertIn("assets/regular/shield-check.svg", docs)
        self.assertIn("bb04d552c0baaaabd90f7eb60760cb0c7ddb7e9f47e4b76e9599ddd7dfd8eaa7", docs)
        self.assertIn("e0ed8d2d4c6f7c0baed041114f3ab967a400f467790b9b9ecfcfc8728fd99480", docs)

    def test_root_actions_keep_authenticated_protocol_boundary(self) -> None:
        main = MAIN.read_text(encoding="utf-8")
        consent = CONSENT.read_text(encoding="utf-8")
        self.assertIn('private static final String SU = "/system/bin/su";', main)
        self.assertIn('new String[]{SU, "--rootctl", enabled ? "enable" : "disable"}', main)
        self.assertIn('new String[]{SU, "--rootctl", grant ? "grant" : "revoke",', main)
        self.assertIn("Integer.toString(uid)}", main)
        self.assertIn("RootConsentProtocol.decide(ConsentActivity.this,", consent)
        self.assertIn('"allow-once"', consent)
        self.assertIn('"allow-always"', consent)

    def test_permissions_use_a_tonal_grouped_list(self) -> None:
        source = MAIN.read_text(encoding="utf-8")
        self.assertIn("appsContainer.setBackground(round(palette.surfaceVariant", source)
        self.assertIn("states.addState(new int[]{}, round(Color.TRANSPARENT, 0));", source)
        self.assertIn("card.setBackground(round(palette.surfaceVariant", source)
        # A default row must not draw the old one-outline-per-app treatment.
        row_background = source[source.index("    private Drawable makeRowBackground()"):source.index(
            "    private ColorStateList switchThumbTint()",
        )]
        self.assertNotIn("palette.outline", row_background)
        self.assertNotIn("palette.outlineSubtle", row_background)

    def test_service_copy_is_concise_and_keeps_security_meaning(self) -> None:
        source = MAIN.read_text(encoding="utf-8")
        self.assertIn("Approved apps can request root.", source)
        self.assertIn("Apps still need approval.", source)
        self.assertIn("Turn on access before approving an app.", source)
        self.assertIn("Run a safe root service check.", source)
        self.assertNotIn("Root commands are available to granted apps.", source)
        self.assertNotIn("Apps cannot run root commands while the service is off.", source)

    def test_saved_grants_are_distinguished_from_effective_root_access(self) -> None:
        source = MAIN.read_text(encoding="utf-8")
        self.assertIn("Root grant saved for this UID; service is off.", source)
        self.assertIn("Root grant saved for this UID; root is unavailable.", source)
        self.assertIn("Revoke saved root grant from UID", source)
        self.assertIn("status.enabled && status.rootVisible", source)

    def test_package_identity_is_secondary_but_remains_accessible(self) -> None:
        source = MAIN.read_text(encoding="utf-8")
        self.assertIn("showAppDetails", source)
        self.assertIn('menu.getMenu().add("Show package details")', source)
        self.assertIn("if (showAppDetails)", source)
        self.assertIn('row.setContentDescription(labels + ". " + uidSummary', source)
        self.assertIn("Packages: \" + packages", source)

    def test_native_search_clear_and_keyboard_focus_contract_remains(self) -> None:
        source = MAIN.read_text(encoding="utf-8")
        self.assertIn('styleSearchIcon("search_close_btn", "phosphor_x_bold")', source)
        self.assertIn("appSearch.setQuery(\"\", true)", source)
        self.assertIn("appSearch.requestFocus()", source)
        self.assertIn("Search installed apps by name, package name, or UID", source)

    def test_compact_large_text_prioritizes_permissions_without_font_clamping(self) -> None:
        source = MAIN.read_text(encoding="utf-8")
        self.assertIn('scroll.setAccessibilityPaneTitle("MeoMeo Root permissions")', source)
        self.assertIn('if (!denseLargeText) root.addView(buildTopBar());', source)
        self.assertIn('TextView appTitle = text(denseLargeText ? "Root access" : "Permissions",', source)
        self.assertIn('rootSwitch.setContentDescription("Root access for apps");', source)
        self.assertIn('compactSearchRow.addView(appSearch, searchParams);', source)
        self.assertIn('compactSearchRow.addView(appMenu, compactMenuParams);', source)
        self.assertIn('root.addView(appHeader, sectionParams(8));', source)
        self.assertNotIn('root.addView(statusCard, sectionParams(8));', source)
        self.assertIn('appHeader.addView(rootSwitch, switchParams);', source)
        self.assertIn('root.addView(statusDetailsCard, sectionParams(8));', source)
        self.assertIn('menu.getMenu().add("Show service details")', source)
        self.assertIn('applyStatusDetailsVisibility();', source)
        # Compactness must not mutate the user's requested font scale or the
        # native switch target. The existing 48dp target remains the guard.
        self.assertNotIn("setFontScale", source)
        self.assertIn('rootSwitch.setMinHeight(dp(48));', source)
        self.assertIn('new LinearLayout.LayoutParams(dp(56), dp(48))', source)
        self.assertIn('button.setMinHeight(dp(MeoMeoDesignTokens.MIN_TARGET_DP));', source)


if __name__ == "__main__":
    unittest.main()
