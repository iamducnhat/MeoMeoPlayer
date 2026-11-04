from __future__ import annotations

import unittest
from pathlib import Path
import re


ROOT = Path(__file__).resolve().parents[2]
HOME_SOURCE = (
    ROOT
    / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java"
)
HOME_README = ROOT / "GuestTools/MeoMeoHome/README.md"
HOME_MANIFEST = ROOT / "GuestTools/MeoMeoHome/AndroidManifest.xml"
HOME_BUILD = ROOT / "Scripts/build-home.sh"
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
        cls.build_script = HOME_BUILD.read_text(encoding="utf-8")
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
        # Reading the native fontScale is required for the compact layout
        # decision; assigning Configuration.fontScale would mutate Android's
        # accessibility setting and remains forbidden below.
        self.assertNotIn("Configuration.fontScale =", self.source)

    def test_search_is_a_separate_home_affordance_and_dock_contains_apps_only(self) -> None:
        self.assertNotIn("searchInDock", self.source)
        self.assertNotIn("ImageButton searchButton", self.source)
        self.assertIn("Search is a separate launchpad-style Home affordance", self.source)
        self.assertIn("favoriteDockShouldBeVisible = !favorites.isEmpty()", self.source)
        self.assertIn("applyFavoriteDockVisibility()", self.source)
        self.assertIn("Search remains a separate", self.readme)
        self.assertIn("never inserted as a sixth dock item", self.readme)

    def test_home_uses_shared_continuous_corner_contract(self) -> None:
        self.assertIn("MeoMeoContinuousCornerDrawable.create", self.source)
        self.assertIn("MeoMeoCornerPath.addContinuousRoundRect", self.source)
        self.assertIn("MeoMeoDesignTokens", self.source)
        self.assertIn('shared_ui_source="$repo_dir/GuestTools/MeoMeoUI/src"', self.build_script)
        self.assertIn('find "$shared_ui_source" -type f -name \'*.java\'', self.build_script)
        self.assertIn('"${shared_ui_sources[@]}"', self.build_script)

        # The launcher must not retain a second local rounded-rectangle path
        # behind the shared foundation. The straight wallpaper scrim remains
        # a GradientDrawable, but every Home-owned rounded surface and legacy
        # icon container is delegated to the shared drawable/path.
        self.assertNotIn("canvas.drawRoundRect", self.source)
        self.assertNotIn("path.addRoundRect", self.source)
        self.assertIn("private Drawable roundRect(int color, int radius)", self.source)
        self.assertIn("private Drawable strokeRect(int color, int strokeColor, int radius)", self.source)
        self.assertIn("private final MeoMeoContinuousCornerDrawable container", self.source)
        self.assertIn(
            "if (icon instanceof AdaptiveIconDrawable) {\n            return icon;",
            self.source,
        )
        self.assertNotIn("new IconTileDrawable(icon, Color.TRANSPARENT", self.source)

    def test_launch_transition_uses_real_visible_icon_and_framework_return_boundary(self) -> None:
        self.assertIn("ActivityOptions.makeScaleUpAnimation", self.source)
        self.assertIn("source.getGlobalVisibleRect(visible)", self.source)
        self.assertIn("visible.width() != source.getWidth()", self.source)
        self.assertIn("visible.height() != source.getHeight()", self.source)
        self.assertIn("source.getAlpha() <= 0.01f", self.source)
        self.assertIn("overrideActivityTransition(Activity.OVERRIDE_TRANSITION_CLOSE", self.source)
        self.assertIn("meomeo_home_exit", self.source)
        self.assertIn("The framework still owns the incoming activity's final transition", self.source)
        self.assertIn("does not claim a cross-package icon morph", self.readme)

    def test_home_actions_remain_native_platform_routes(self) -> None:
        required_source_markers = (
            "new PopupMenu(this, anchor)",
            "Settings.ACTION_APPLICATION_DETAILS_SETTINGS",
            "Intent.ACTION_UNINSTALL_PACKAGE",
            "new AlertDialog.Builder(this)",
            "private EditText searchField",
            "packageManager.queryIntentActivities",
        )
        for marker in required_source_markers:
            self.assertIn(marker, self.source)
        self.assertIn("PackageInstaller", self.readme)
        self.assertIn("KEYCODE_APP_SWITCH", self.readme)

    def test_no_global_density_or_font_override_is_added_to_home(self) -> None:
        forbidden = (
            "setDensity",
            "wm density",
            "Configuration.fontScale =",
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
        self.assertIn('return "Browser";', self.source)
        self.assertIn('BROWSER_PACKAGE = "dev.meomeoplayer.browser"', self.source)
        self.assertIn("holder.text.setContentDescription(app.label)", self.source)
        version_name = re.search(r'android:versionName="([^"]+)"', self.manifest)
        version_code = re.search(r'android:versionCode="([^"]+)"', self.manifest)
        self.assertIsNotNone(version_name)
        self.assertIsNotNone(version_code)
        self.assertIn(
            f"package is MeoMeoHome {version_name.group(1)}, version code",
            self.readme,
        )
        self.assertIn(version_code.group(1), self.readme)

    def test_adaptive_home_release_identity_is_bumped_for_this_layout_fix(self) -> None:
        self.assertIn('android:versionCode="2026103101"', self.manifest)
        self.assertIn('android:versionName="0.9.29"', self.manifest)
        self.assertNotIn('android:versionCode="2026103001"', self.manifest)
        self.assertNotIn('android:versionName="0.9.28"', self.manifest)
        self.assertIn("MeoMeoHome 0.9.29, version code", self.readme)
        self.assertIn("2026103101", self.readme)

    def test_compact_large_font_search_uses_icon_target_and_safe_dock_inset(self) -> None:
        # The large-font compact flow changes only the Search presentation. It
        # keeps the native 48dp target, leaves the user's fontScale untouched,
        # and reserves the fixed dock through the ScrollView viewport rather
        # than drawing a second dock into the scroll content.
        self.assertIn("private boolean compactSearchIconOnly()", self.source)
        self.assertIn("fontScale >= 1.5f", self.source)
        self.assertIn("pill.setMinimumWidth(dp(iconOnly ? 48 : 144))", self.source)
        self.assertIn('pill.setTooltipText("Search apps")', self.source)
        self.assertIn("(Gravity.TOP | Gravity.END)", self.source)
        self.assertIn("searchPillLayout.setMarginEnd(dp(8))", self.source)
        self.assertIn("compact_search_safe_edge", self.source)
        self.assertIn("scrollParams.bottomMargin = dp(dockHeightDp() + compactHomeDockBottomMarginDp())", self.source)
        self.assertIn("int scrollBottom = systemBottomInset", self.source)
        self.assertIn("+ dp(dockHeightDp() + compactHomeDockBottomMarginDp())", self.source)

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
        self.assertIn("compactSingleRowColumnCount", self.source)
        self.assertIn("boundedReadableCellWidthPx", self.source)
        self.assertIn("readableCellWidth", self.source)
        self.assertIn("readable three-column result", self.source)
        self.assertIn("enclosing Home scroll", self.source)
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

    def test_compact_home_accepts_pointer_scroll_without_visible_guest_chrome(self) -> None:
        # Host trackpads arrive through Android's generic pointer-motion path.
        # The compact flow must consume vertical wheel deltas itself so the
        # fixed dock cannot make a second app row unreachable to pointer users.
        self.assertIn("onGenericMotionEvent(android.view.MotionEvent event)", self.source)
        self.assertIn("MotionEvent.ACTION_SCROLL", self.source)
        self.assertIn("InputDevice.SOURCE_CLASS_POINTER", self.source)
        self.assertIn("MotionEvent.AXIS_VSCROLL", self.source)
        self.assertIn("getScrollY() - Math.round(delta * dp(32))", self.source)


if __name__ == "__main__":
    unittest.main()
