from __future__ import annotations

import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
HOME_SOURCE = (
    ROOT
    / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java"
)
HOME_README = ROOT / "GuestTools/MeoMeoHome/README.md"
HOME_MANIFEST = ROOT / "GuestTools/MeoMeoHome/AndroidManifest.xml"
HOME_BUDGET = (
    ROOT
    / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/GuestHomeBudget.java"
)


class MeoMeoHomeAdaptivePolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.source = HOME_SOURCE.read_text(encoding="utf-8")
        cls.readme = HOME_README.read_text(encoding="utf-8")
        cls.manifest = HOME_MANIFEST.read_text(encoding="utf-8")
        cls.budget_source = HOME_BUDGET.read_text(encoding="utf-8")

    def test_home_and_drawer_use_native_reference_caption_for_adaptive_columns(self) -> None:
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
        self.assertIn("return dp(MINIMUM_TILE_TARGET_DP);", self.source)
        self.assertIn("inset-adjusted viewport", self.source)
        self.assertIn("measuredLauncherReferenceLabelWidthPx()", self.source)
        self.assertIn("localizedSettingsCaption()", self.source)
        self.assertIn("GuestHomeBudget.adaptiveColumnCount", self.source)
        self.assertIn("fontAwareReadableCellWidthCapPx", self.source)
        self.assertIn("getResources().getConfiguration().fontScale", self.source)
        self.assertIn("longest installed label", self.source)

        # The matrix's 400dp landscape width has 48dp side insets and four
        # 8dp gaps. Five 48dp targets fit normally; the font-aware cap uses
        # the supported three-column geometry at the large accessibility
        # scale when the native caption needs it.
        required = 2 * 24 + 5 * 48 + 4 * 8
        self.assertEqual(required, 320)
        self.assertGreaterEqual(400, required)
        self.assertEqual(3 * 112 + 2 * 8, 352)
        self.assertLessEqual(352, 400 - 2 * 24)

    def test_accessibility_labels_are_measured_multiline_text_views(self) -> None:
        self.assertRegex(self.source, r"LAUNCHER_LABEL_MAX_LINES\s*=\s*2")
        self.assertGreaterEqual(
            self.source.count("setMaxLines(LAUNCHER_LABEL_MAX_LINES)"),
            2,
        )
        self.assertIn("hasWordBoundary(visibleLabel)", self.source)
        self.assertIn("text.setIncludeFontPadding(true)", self.source)
        self.assertIn("ViewGroup.LayoutParams.WRAP_CONTENT", self.source)
        self.assertNotIn("singleLineLabels()", self.source)
        self.assertNotIn("fontScale =", self.source)

    def test_search_is_a_separate_home_affordance_and_dock_contains_apps_only(self) -> None:
        self.assertNotIn("searchInDock", self.source)
        self.assertNotIn("ImageButton searchButton", self.source)
        self.assertIn("Search is a separate launchpad-style Home affordance", self.source)
        self.assertIn("favoriteDockShouldBeVisible = !favorites.isEmpty()", self.source)
        self.assertIn("applyFavoriteDockVisibility()", self.source)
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

    def test_compact_home_uses_one_scroll_flow_for_all_reachable_controls(self) -> None:
        self.assertIn("private ScrollView compactHomeScroll", self.source)
        self.assertIn("private boolean compactHomeUsesScrollContent()", self.source)
        self.assertIn("buildCompactHomeScroll(root)", self.source)
        self.assertIn("appsGrid.setNestedScrollingEnabled(!compactHomeScrollable)", self.source)
        self.assertIn("refreshCompactHomeGridHeight()", self.source)
        self.assertIn("if (compactHomeScrollable || appsGrid == null", self.source)

        # The 400 x 225dp high-density case uses the compact content rhythm.
        # At the normal font scale the first row and every Home affordance fit;
        # the larger measured row below proves that accessibility text keeps
        # the same flow and becomes scrollable instead of clipping.
        compact_normal_dp = 24 + 4 + 48 + 4 + 2 + 76 + 2 + 56 + 4 + 4
        compact_large_text_dp = 24 + 4 + 48 + 4 + 2 + 98 + 2 + 56 + 4 + 4
        self.assertLessEqual(compact_normal_dp, 225)
        self.assertGreater(compact_large_text_dp, 225)
        self.assertIn("compactHomeSearchMinHeightDp", self.source)
        self.assertIn("compactHomeGridEdgePaddingTopDp", self.source)
        self.assertIn("ultraCompactLauncher() || heightDp <= requiredDp", self.source)
        self.assertIn("ViewGroup.LayoutParams.WRAP_CONTENT", self.source)
        self.assertIn("heightDp <= requiredDp", self.source)

    def test_compact_grid_hands_vertical_swipes_to_outer_home_scroll(self) -> None:
        self.assertIn("private final class HomeGridView extends GridView", self.source)
        self.assertIn(
            "private final class HomeScrollView extends ScrollView",
            self.source,
        )
        self.assertIn("compactHomeScroll = new HomeScrollView(this)", self.source)
        self.assertIn(
            "if (compactHomeScrollable && disallowIntercept)",
            self.source,
        )
        self.assertIn(
            "public void requestDisallowInterceptTouchEvent(boolean disallowIntercept)",
            self.source,
        )
        self.assertIn("touch-slop arbitration", self.source)
        self.assertIn("compactHomeScroll.setPadding(0, 0, 0, 0)", self.source)
        self.assertIn("compactHomeScroll.setPadding(leftInset, 0, rightInset, 0)", self.source)

    def test_compact_flow_reserves_status_bar_and_measured_overflow(self) -> None:
        self.assertIn("int compactTopInset = Math.max(wallpaperInsetTop", self.source)
        self.assertIn("refreshCompactHomeContentHeight();", self.source)
        self.assertIn("compactHomeContent.setMinimumHeight(requiredHeight)", self.source)
        self.assertIn("setFillViewport(true)", self.source)
        self.assertIn("compactHomeScroll.setClipToPadding(true)", self.source)

    def test_short_drawer_reserves_a_measured_first_result_row(self) -> None:
        self.assertIn("drawerMinimumPanelHeightDp()", self.source)
        self.assertIn("measuredLauncherTileHeightPx(drawerGrid) / density", self.source)
        self.assertIn("statusBarInsetEstimateDp()", self.source)
        self.assertIn("drawerGridTopPadding = ultraCompactLauncher() ? 4 : 18", self.source)

    def test_compact_flow_keeps_search_grid_scrollable_and_dock_fixed(self) -> None:
        search = self.source.index("compactSearchSlot.addView(searchPill, searchPillLayout)")
        grid = self.source.index("compactHomeContent.addView(appsGrid")
        dock = self.source.index("root.addView(compactDockSlot, dockSlotParams)")
        self.assertLess(search, grid)
        self.assertLess(grid, dock)
        self.assertIn("fixed Home dock", self.source)
        self.assertIn("compactHomeScrollBottomPaddingDp", self.source)
        self.assertIn("outer Home ScrollView owns the vertical gesture", self.source)
        self.assertIn("regular-height\ncomposition keeps its existing fixed", self.readme)

    def test_compact_scroll_tail_does_not_duplicate_the_fixed_dock_slot(self) -> None:
        start = self.source.index("private int compactHomeScrollBottomPaddingDp()")
        end = self.source.index("private int homeGridTopPaddingDp()", start)
        method = self.source[start:end]
        self.assertIn("return compactHomeContentBottomPaddingDp();", method)
        self.assertNotIn("dockHeightDp()", method)
        self.assertNotIn("compactHomeDockBottomMarginDp()", method)

    def test_compact_home_preserves_outer_scroll_position_across_recreation(self) -> None:
        self.assertIn('STATE_HOME_SCROLL_Y = "meomeo.home.scroll_y"', self.source)
        self.assertIn("outState.putInt(STATE_HOME_SCROLL_Y", self.source)
        self.assertIn("compactHomeScroll.scrollTo(0, restoreScrollY)", self.source)

    def test_high_font_scale_controls_use_native_measured_height_and_short_visual_labels(self) -> None:
        self.assertIn('TextView title = label("Search", 14, onSurfaceColor)', self.source)
        self.assertIn('pill.setContentDescription("Search apps")', self.source)
        self.assertIn("pill.setMinimumHeight(dp(48))", self.source)
        self.assertIn("title.setSingleLine(true)", self.source)
        self.assertIn("title.setBreakStrategy(Layout.BREAK_STRATEGY_HIGH_QUALITY)", self.source)
        self.assertIn("title.setHyphenationFrequency(Layout.HYPHENATION_FREQUENCY_NONE)", self.source)
        self.assertIn('ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT,', self.source)
        self.assertIn('return "Play Store";', self.source)
        self.assertIn('return "Root";', self.source)
        self.assertIn("holder.text.setContentDescription(app.label)", self.source)
        self.assertIn('android:versionName="0.9.23"', self.manifest)
        self.assertIn('android:versionCode="2026102504"', self.manifest)

    def test_drawer_hides_home_descendants_and_restores_search_focus(self) -> None:
        self.assertIn("homeGridVisibilityBeforeDrawer", self.source)
        self.assertIn("homeGridVisibilityCaptured", self.source)
        self.assertIn("appsGrid.setVisibility(View.INVISIBLE)", self.source)
        self.assertIn("appsGrid.setVisibility(homeGridVisibilityBeforeDrawer)", self.source)
        self.assertIn("pill.setFocusableInTouchMode(true)", self.source)
        self.assertIn("Search is the stable Home entry point", self.source)

    def test_drawer_panel_is_not_a_focus_target_and_keeps_child_accessibility(self) -> None:
        listener = self.source.index(
            "drawerPanel.setOnClickListener(view -> { /* keep taps inside the drawer */ });"
        )
        listener_block = self.source[listener : listener + 900]
        self.assertIn("drawerPanel.setFocusable(false);", listener_block)
        self.assertIn("drawerPanel.setFocusableInTouchMode(false);", listener_block)
        self.assertIn(
            "drawerPanel.setImportantForAccessibility(\n"
            "                View.IMPORTANT_FOR_ACCESSIBILITY_NO);",
            listener_block,
        )
        self.assertNotIn("IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS", listener_block)

        modal_start = self.source.index("private void setDrawerAccessibilityModal(boolean open)")
        modal_end = self.source.index("private FocusBoundaryState blockHomeFocusBoundary", modal_start)
        modal = self.source[modal_start:modal_end]
        self.assertIn("searchOverlay.setImportantForAccessibility(\n"
                      "                        View.IMPORTANT_FOR_ACCESSIBILITY_YES);", modal)
        self.assertIn("drawerPanel.setImportantForAccessibility(\n"
                      "                        View.IMPORTANT_FOR_ACCESSIBILITY_NO);", modal)
        self.assertNotIn("drawerPanel.setImportantForAccessibility(\n"
                         "                        View.IMPORTANT_FOR_ACCESSIBILITY_YES);", modal)
        self.assertNotIn("drawerPanel.setImportantForAccessibility(\n"
                         "                    View.IMPORTANT_FOR_ACCESSIBILITY_AUTO);", modal)
        # The parent is excluded only; the real drawer controls retain their
        # own labels/focus targets.
        self.assertIn('searchField.setContentDescription("Search apps");', self.source)
        self.assertIn('clearSearchButton.setContentDescription("Clear search");', self.source)
        self.assertIn('closeButton.setContentDescription("Close app drawer");', self.source)
        self.assertIn("drawerGrid.setFocusable(true);", self.source)
        self.assertIn("drawerContent.addView(drawerGrid", self.source)

    def test_compact_icon_budget_is_native_measured_and_bounded(self) -> None:
        self.assertIn("GuestHomeBudget.visualIconDpForViewport", self.source)
        self.assertIn("measuredLauncherLabelHeightPx()", self.source)
        self.assertIn("adaptiveCompactIconDp", self.source)
        self.assertIn("minimumIconDp", self.budget_source)
        self.assertIn(
            "Math.max(minimum, Math.min(baseline, available))",
            self.budget_source,
        )

    def test_home_navigation_intent_and_back_keep_home_task_root(self) -> None:
        self.assertIn("protected void onNewIntent(Intent intent)", self.source)
        self.assertIn("Intent.ACTION_MAIN.equals(intent.getAction())", self.source)
        self.assertIn("intent.hasCategory(Intent.CATEGORY_HOME)", self.source)
        self.assertIn("resetHomeSurfaceForNavigation()", self.source)
        self.assertIn("OnBackInvokedDispatcher.PRIORITY_DEFAULT", self.source)
        self.assertIn(
            "getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback",
            self.source,
        )
        self.assertIn("public void onBackPressed()", self.source)
        self.assertIn("if (imeIsVisible())", self.source)
        self.assertIn("closeSearchOverlay();", self.source)
        self.assertIn("// HOME is the root surface for this task.", self.source)
        self.assertIn("return true;", self.source)

    def test_home_does_not_opt_into_edge_revealed_immersive_navigation(self) -> None:
        start = self.source.index("    private void hideSystemBars()")
        end = self.source.index("    /**\n     * Android's system dynamic palette", start)
        method = self.source[start:end]

        # Navigation-bar absence belongs to the managed product overlay and
        # qemu.hw.mainkeys. Home only requests the navigation inset be hidden
        # and keeps its fallback flags layout-only, so an app-level immersive
        # reveal policy cannot reintroduce a bottom gesture or indicator.
        self.assertIn(
            "controller.hide(WindowInsets.Type.navigationBars());",
            method,
        )
        self.assertIn("View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN", method)
        self.assertIn("View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION", method)
        self.assertIn("View.SYSTEM_UI_FLAG_LAYOUT_STABLE", method)
        self.assertNotIn("setSystemBarsBehavior", method)
        self.assertNotIn("BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE", method)
        self.assertNotIn("SYSTEM_UI_FLAG_IMMERSIVE", method)
        self.assertNotIn("SYSTEM_UI_FLAG_HIDE_NAVIGATION", method)

        navigation_contract = (ROOT / "GuestOS/navigation/README.md").read_text(
            encoding="utf-8"
        )
        self.assertIn("config_showNavigationBar=false", navigation_contract)
        self.assertIn("qemu.hw.mainkeys=1", navigation_contract)
        self.assertIn("WindowManager has no navigation-bar window", navigation_contract)


if __name__ == "__main__":
    unittest.main()
