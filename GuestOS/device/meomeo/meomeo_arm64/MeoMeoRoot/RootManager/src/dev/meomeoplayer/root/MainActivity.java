// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.root;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.RippleDrawable;
import android.graphics.drawable.StateListDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.provider.Settings;
import android.util.Log;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.PopupMenu;
import android.widget.SearchView;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;

import dev.meomeoplayer.ui.MeoMeoContinuousCornerDrawable;
import dev.meomeoplayer.ui.MeoMeoDensity;
import dev.meomeoplayer.ui.MeoMeoDesignTokens;
import android.widget.Toast;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

/**
 * The in-guest consent surface for the developer root service.
 *
 * Root grants are stored by Android UID in meomeorootd. A UID can own more than
 * one package, so each row keeps every package identity available through the
 * row's accessibility description and the optional More > package details
 * view. This is deliberate: granting a shared UID grants every package in
 * that group, while an unlisted UID remains denied by default.
 */
public final class MainActivity extends Activity {
    private static final String SU = "/system/bin/su";
    private static final String TAG = "MeoMeoRoot";
    private static final int MAX_COMMAND_OUTPUT = 64 * 1024;
    private static final long COMMAND_TIMEOUT_MS = 8_000L;

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Object processLock = new Object();
    private volatile java.lang.Process activeProcess;
    private volatile boolean destroyed;

    private Switch rootSwitch;
    private TextView state;
    private TextView testOutput;
    private TextView appsSummary;
    private TextView rootAccessDetail;
    private TextView statusDetail;
    private TextView uidPolicySummary;
    private LinearLayout appsContainer;
    private View statusIndicator;
    private TextView statusEyebrow;
    private SearchView appSearch;
    private Button appMenu;
    private Button rootTestButton;
    private View notificationRecovery;
    private View statusDetailsCard;
    private Palette palette;
    private boolean updating;
    private boolean busy;
    private boolean showSystemApps;
    private boolean showAppDetails;
    private boolean showStatusDetails;
    private String appQuery = "";
    private boolean compactLayout;
    private boolean largeTextLayout;
    private RootStatus currentStatus;
    private List<InstalledApp> installedApps = Collections.emptyList();
    private String appsSummaryFailure;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        palette = Palette.from(this);
        configureSystemBars();
        setContentView(buildContent());
        if (savedInstanceState != null) {
            appQuery = savedInstanceState.getString(STATE_QUERY, "");
            showSystemApps = savedInstanceState.getBoolean(STATE_SHOW_SYSTEM, false);
            showAppDetails = savedInstanceState.getBoolean(STATE_SHOW_DETAILS, false);
            showStatusDetails = savedInstanceState.getBoolean(STATE_SHOW_STATUS_DETAILS, false);
            if (appSearch != null) appSearch.setQuery(appQuery, false);
            applyStatusDetailsVisibility();
        }
        updateNotificationRecoveryVisibility();
        refreshStatus();
    }

    private static final String STATE_QUERY = "dev.meomeoplayer.root.state.QUERY";
    private static final String STATE_SHOW_SYSTEM = "dev.meomeoplayer.root.state.SHOW_SYSTEM";
    private static final String STATE_SHOW_DETAILS = "dev.meomeoplayer.root.state.SHOW_DETAILS";
    private static final String STATE_SHOW_STATUS_DETAILS =
            "dev.meomeoplayer.root.state.SHOW_STATUS_DETAILS";

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        outState.putString(STATE_QUERY, appQuery);
        outState.putBoolean(STATE_SHOW_SYSTEM, showSystemApps);
        outState.putBoolean(STATE_SHOW_DETAILS, showAppDetails);
        outState.putBoolean(STATE_SHOW_STATUS_DETAILS, showStatusDetails);
        super.onSaveInstanceState(outState);
    }

    @Override
    protected void onResume() {
        super.onResume();
        updateNotificationRecoveryVisibility();
        if (rootSwitch != null) refreshStatus();
    }

    @Override
    protected void onDestroy() {
        destroyed = true;
        java.lang.Process process;
        synchronized (processLock) {
            process = activeProcess;
        }
        if (process != null) process.destroyForcibly();
        executor.shutdownNow();
        super.onDestroy();
    }

    private View buildContent() {
        compactLayout = isCompactWindow();
        largeTextLayout = isLargeTextLayout();
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(palette.background);
        scroll.setFillViewport(true);
        scroll.setAccessibilityPaneTitle("MeoMeo Root permissions");
        // The scroll container owns the system-bar insets.  Clipping to its
        // padding keeps a scrolled child from painting into the status-bar or
        // IME-safe viewport at high density and large font scales.
        scroll.setClipToPadding(true);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPaddingRelative(dp(MeoMeoDesignTokens.pageInsetDp(compactLayout)),
                dp(compactLayout ? 10 : 16),
                dp(MeoMeoDesignTokens.pageInsetDp(compactLayout)),
                dp(compactLayout ? 16 : 24));
        scroll.addView(root);

        // Android 16 may place an application edge-to-edge when the device
        // target is recent. Keep the content below the real system bars while
        // retaining the compact Pixel-like margins inside the app.
        scroll.setOnApplyWindowInsetsListener((view, insets) -> {
            int top = insets.getInsets(WindowInsets.Type.statusBars()).top;
            int navigationBottom = insets.getInsets(WindowInsets.Type.navigationBars()).bottom;
            int imeBottom = insets.getInsets(WindowInsets.Type.ime()).bottom;
            int bottom = Math.max(navigationBottom, imeBottom);
            // Keep the product's internal content margins on the child.  The
            // outer padding is reserved for the real system bars so the
            // child's status card cannot bleed under the status bar while it
            // is being scrolled.
            view.setPaddingRelative(0, top, 0, bottom);
            return insets;
        });

        // At a short viewport with large text, keep the global root switch and
        // the app search in the first measured screen. Verbose status copy is
        // rendered as a secondary detail below the search instead of pushing
        // the primary controls below several wrapped paragraphs.
        boolean denseLargeText = compactLayout && largeTextLayout;
        // The brand mark and title are useful orientation in a normal window,
        // but they are not a primary permission control. Omitting that
        // decoration in the compact large-text layout leaves the user's
        // Search, permission heading, and root switch in one scroll surface;
        // the activity pane title above keeps the screen announced to TalkBack.
        if (!denseLargeText) root.addView(buildTopBar());
        boolean stackStatus = largeTextLayout && !denseLargeText;
        boolean deferVerboseStatus = denseLargeText;

        LinearLayout statusCard = surfaceCard();
        statusCard.setPaddingRelative(dp(compactLayout ? 14 : 16),
                dp(compactLayout ? 11 : 16),
                dp(compactLayout ? 12 : 14),
                dp(compactLayout ? 11 : 14));
        LinearLayout statusHeader = stackStatus ? verticalColumn() : horizontalRow();
        statusHeader.setGravity(stackStatus ? Gravity.START : Gravity.CENTER_VERTICAL);
        statusIndicator = new View(this);
        statusIndicator.setBackground(round(palette.neutralIndicator, dp(99)));
        LinearLayout.LayoutParams indicatorParams = new LinearLayout.LayoutParams(dp(10), dp(10));
        indicatorParams.gravity = Gravity.TOP;
        indicatorParams.topMargin = dp(stackStatus ? 2 : 4);
        if (stackStatus) indicatorParams.bottomMargin = dp(8);
        statusHeader.addView(statusIndicator, indicatorParams);
        LinearLayout statusCopy = verticalColumn();
        statusCopy.setPaddingRelative(dp(stackStatus ? 0 : 10), 0, 0, 0);
        statusEyebrow = text("ROOT SERVICE", 11, palette.secondaryText);
        statusEyebrow.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        statusEyebrow.setLetterSpacing(0.08f);
        statusCopy.addView(statusEyebrow);
        state = text("Checking root service…", 17, palette.primaryText);
        state.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        state.setPaddingRelative(0, dp(compactLayout ? 2 : 3), 0, 0);
        statusCopy.addView(state);
        statusHeader.addView(statusCopy, stackStatus
                ? new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT)
                : new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f));
        // At the compact large-text configuration the app accessor must be
        // reachable before the verbose service explanation.  Keep the
        // service header alive, but attach it to the deferred details card
        // below the app section (see below) instead of consuming the first
        // viewport here.
        if (!denseLargeText) statusCard.addView(statusHeader);

        LinearLayout switchRow = stackStatus ? verticalColumn() : horizontalRow();
        switchRow.setGravity(stackStatus ? Gravity.START : Gravity.CENTER_VERTICAL);
        switchRow.setPaddingRelative(0, dp(compactLayout ? 5 : 14), 0, 0);
        LinearLayout switchCopy = verticalColumn();
        TextView switchTitle = text("Root access", 15, palette.primaryText);
        switchTitle.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        switchCopy.addView(switchTitle);
        rootAccessDetail = text("Turn on access before approving an app.", 12,
                palette.secondaryText);
        if (!denseLargeText) switchCopy.addView(rootAccessDetail);
        switchRow.addView(switchCopy, stackStatus
                ? new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT)
                : new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f));
        rootSwitch = new Switch(this);
        rootSwitch.setContentDescription("Root access for apps");
        rootSwitch.setMinWidth(dp(52));
        rootSwitch.setMinHeight(dp(48));
        rootSwitch.setThumbTintList(switchThumbTint());
        rootSwitch.setTrackTintList(switchTrackTint());
        rootSwitch.setOnCheckedChangeListener((button, checked) -> {
            if (!updating && !busy) updateRoot(checked);
        });
        LinearLayout.LayoutParams switchParams = new LinearLayout.LayoutParams(dp(56), dp(48));
        if (stackStatus) {
            switchParams.gravity = Gravity.START;
            switchParams.topMargin = dp(8);
        }
        if (!denseLargeText) {
            switchRow.addView(rootSwitch, switchParams);
            statusCard.addView(switchRow);
            root.addView(statusCard, sectionParams(0));
        }

        // At large accessibility scales a horizontal title/action row can no
        // longer reserve a readable width for both controls. Stack the
        // overflow action below the heading so the title and its summary keep
        // their start edge and never sit underneath the button in RTL.
        LinearLayout appHeaderCopy = verticalColumn();
        TextView appTitle = text(denseLargeText ? "Root access" : "Permissions", denseLargeText ? 15
                : (compactLayout ? 20 : 22), palette.primaryText);
        appTitle.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        appTitle.setAccessibilityHeading(true);
        appHeaderCopy.addView(appTitle);
        appsSummary = text("Loading apps…", 13, palette.secondaryText);
        appsSummary.setPaddingRelative(0, dp(compactLayout ? 2 : 4), 0, 0);
        if (denseLargeText) appsSummary.setVisibility(View.GONE);
        appHeaderCopy.addView(appsSummary);
        uidPolicySummary = text(
                "Shared UIDs share one grant. Package details are in More.",
                12, palette.tertiaryText);
        uidPolicySummary.setPaddingRelative(0, dp(compactLayout ? 3 : 5), 0, 0);
        if (!deferVerboseStatus) appHeaderCopy.addView(uidPolicySummary);
        // Keep the overflow action as a labelled native button. A text label
        // remains legible at large font scales and avoids a legacy platform
        // glyph whose optical weight does not match the guest's icon family.
        appMenu = actionButton("More", true);
        appMenu.setContentDescription("App list options");
        appMenu.setMinWidth(dp(72));
        appMenu.setOnClickListener(view -> showAppMenu());

        LinearLayout appHeader;
        boolean stackAppHeader = largeTextLayout && !denseLargeText;
        if (denseLargeText) {
            // The compact large-text surface uses this row for the primary
            // permission heading and the global root switch. More belongs in
            // the Search row below; keeping it out of this row prevents a
            // labelled action from forcing Permissions down another line.
            appHeader = horizontalRow();
            appHeader.setGravity(Gravity.CENTER_VERTICAL);
            appHeader.addView(appHeaderCopy, new LinearLayout.LayoutParams(
                    0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f));
            appHeader.addView(rootSwitch, switchParams);
        } else {
            appHeader = stackAppHeader ? verticalColumn() : horizontalRow();
            appHeader.setGravity(stackAppHeader ? Gravity.START : Gravity.CENTER_VERTICAL);
            if (stackAppHeader) {
                appHeader.addView(appHeaderCopy, new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT));
            } else {
                appHeader.addView(appHeaderCopy, new LinearLayout.LayoutParams(0,
                        LinearLayout.LayoutParams.WRAP_CONTENT, 1f));
            }
            LinearLayout.LayoutParams menuParams = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            menuParams.gravity = stackAppHeader ? Gravity.START : Gravity.CENTER_VERTICAL;
            if (stackAppHeader) menuParams.topMargin = dp(8);
            appHeader.addView(appMenu, menuParams);
            root.addView(appHeader, sectionParams(compactLayout ? 14 : 24));
        }

        // Keep the platform SearchView's query, focus, IME, accessibility, and
        // clear-button behavior.  The app style removes the legacy material
        // query/submit backgrounds and supplies the shared Phosphor glyphs;
        // defStyleAttr=0 is intentional so the explicit defStyleRes wins over
        // the theme's default searchViewStyle on both light and dark themes.
        appSearch = new SearchView(this, null, 0,
                R.style.Widget_MeomeoRoot_SearchView);
        appSearch.setIconifiedByDefault(false);
        appSearch.setQueryHint("Search apps");
        appSearch.setSubmitButtonEnabled(false);
        appSearch.setContentDescription(
                "Search installed apps by name, package name, or UID");
        appSearch.setPaddingRelative(dp(4), 0, dp(4), 0);
        appSearch.setBackground(round(palette.surfaceVariant,
                dp(MeoMeoDesignTokens.surfaceRadiusDp(compactLayout))));
        styleSearchField();
        appSearch.setOnQueryTextListener(new SearchView.OnQueryTextListener() {
            @Override
            public boolean onQueryTextSubmit(String query) {
                appQuery = query == null ? "" : query.trim();
                renderCurrentApps();
                return true;
            }

            @Override
            public boolean onQueryTextChange(String newText) {
                appQuery = newText == null ? "" : newText.trim();
                renderCurrentApps();
                return true;
            }
        });
        LinearLayout.LayoutParams searchParams = denseLargeText
                ? new LinearLayout.LayoutParams(0, dp(64), 1f)
                : sectionParams(compactLayout ? 8 : 12);
        // SearchView's text follows the user's font scale. Give the native
        // control enough vertical room for a two-times scale without clipping
        // the baseline or its clear/search affordances. Dense compact mode
        // reserves 64dp in its shared Search/More row; the regular large-text
        // mode keeps its 76dp single-row measurement. The text itself remains
        // at the user's requested accessibility scale.
        if (!denseLargeText) {
            searchParams.height = dp(largeTextLayout ? 76 : (compactLayout ? 52 : 56));
            root.addView(appSearch, searchParams);
        }

        if (denseLargeText) {
            // Dense accessibility layout: Search and More share one measured
            // row, then Permissions and the explicit Root access switch share
            // the next row. The app rows follow immediately; service prose is
            // available in the deferred details card below the list.
            LinearLayout compactSearchRow = horizontalRow();
            compactSearchRow.setGravity(Gravity.CENTER_VERTICAL);
            compactSearchRow.addView(appSearch, searchParams);
            LinearLayout.LayoutParams compactMenuParams = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT);
            compactMenuParams.gravity = Gravity.CENTER_VERTICAL;
            compactMenuParams.setMarginStart(dp(8));
            compactSearchRow.addView(appMenu, compactMenuParams);
            root.addView(compactSearchRow, sectionParams(8));
            root.addView(appHeader, sectionParams(8));
        }

        statusDetail = text("", 12, palette.secondaryText);
        statusDetail.setPaddingRelative(0, dp(2), 0, 0);
        statusDetail.setVisibility(View.GONE);
        statusDetail.setContentDescription("Root service details");
        if (!denseLargeText) {
            root.addView(statusDetail, sectionParams(deferVerboseStatus ? 3 : 0));
            if (deferVerboseStatus) {
                // Keep the UID policy available after the prominent search
                // field, where it cannot displace keyboard focus or the app
                // accessor.
                root.addView(uidPolicySummary, sectionParams(2));
            }
        } else {
            LinearLayout deferredStatusCard = surfaceCard();
            deferredStatusCard.setPaddingRelative(dp(14), dp(11), dp(14), dp(11));
            deferredStatusCard.addView(statusHeader);
            deferredStatusCard.addView(rootAccessDetail, sectionParams(2));
            deferredStatusCard.addView(statusDetail, sectionParams(2));
            deferredStatusCard.addView(uidPolicySummary, sectionParams(2));
            statusDetailsCard = deferredStatusCard;
        }

        appsContainer = new LinearLayout(this);
        appsContainer.setOrientation(LinearLayout.VERTICAL);
        appsContainer.setBackground(round(palette.surfaceVariant,
                dp(MeoMeoDesignTokens.surfaceRadiusDp(compactLayout))));
        int listInset = dp(compactLayout ? 4 : 6);
        appsContainer.setPaddingRelative(listInset, listInset, listInset, listInset);
        root.addView(appsContainer, sectionParams(compactLayout ? 8 : 10));
        if (denseLargeText) {
            // Service prose is useful on demand but should not displace the
            // permission rows at 400x225dp. More > Show service details
            // expands this same card without changing the root protocol.
            root.addView(statusDetailsCard, sectionParams(8));
            applyStatusDetailsVisibility();
        }

        LinearLayout testCard = surfaceCard();
        testCard.setPaddingRelative(dp(compactLayout ? 14 : 16),
                dp(compactLayout ? 11 : 13),
                dp(compactLayout ? 14 : 16),
                dp(compactLayout ? 11 : 13));
        LinearLayout testHeader = largeTextLayout ? verticalColumn() : horizontalRow();
        testHeader.setGravity(largeTextLayout ? Gravity.START : Gravity.CENTER_VERTICAL);
        LinearLayout testCopy = verticalColumn();
        TextView testTitle = text("Test root access", 15, palette.primaryText);
        testTitle.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        testCopy.addView(testTitle);
        testCopy.addView(text("Run a safe root service check.",
                12, palette.secondaryText));
        testHeader.addView(testCopy, largeTextLayout
                ? new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT)
                : new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f));
        rootTestButton = actionButton("Test", false);
        rootTestButton.setOnClickListener(view -> runRootTest());
        rootTestButton.setContentDescription("Test root access");
        LinearLayout.LayoutParams testButtonParams = buttonParams();
        if (largeTextLayout) {
            testButtonParams.setMarginStart(0);
            testButtonParams.topMargin = dp(10);
            testButtonParams.gravity = Gravity.START;
        }
        testHeader.addView(rootTestButton, testButtonParams);
        testCard.addView(testHeader);
        testOutput = text("", 13, palette.secondaryText);
        testOutput.setPaddingRelative(0, dp(12), 0, 0);
        testCard.addView(testOutput);
        root.addView(testCard, sectionParams(20));

        LinearLayout notificationCard = surfaceCard();
        notificationCard.setPaddingRelative(dp(compactLayout ? 14 : 16),
                dp(compactLayout ? 11 : 14),
                dp(compactLayout ? 14 : 16),
                dp(compactLayout ? 11 : 14));
        TextView notificationTitle = text("Notifications are off", 15, palette.primaryText);
        notificationTitle.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        notificationCard.addView(notificationTitle);
        TextView notificationDetail = text(
                "Notifications are used when Android cannot open an approval dialog directly.",
                13, palette.secondaryText);
        notificationDetail.setPaddingRelative(0, dp(4), 0, 0);
        notificationCard.addView(notificationDetail);
        Button notificationSettings = actionButton("Open notification settings", true);
        notificationSettings.setContentDescription("Open MeoMeo Root notification settings");
        notificationSettings.setOnClickListener(view -> openNotificationSettings());
        LinearLayout.LayoutParams notificationButtonParams = buttonParams();
        notificationButtonParams.topMargin = dp(10);
        notificationCard.addView(notificationSettings, notificationButtonParams);
        notificationRecovery = notificationCard;
        root.addView(notificationCard, sectionParams(12));
        scroll.requestApplyInsets();
        return scroll;
    }

    private void styleSearchField() {
        // Keep the text appearance tied to the runtime dynamic palette.  The
        // resource style owns SearchView's query/submit backgrounds and icon
        // sources; this text adjustment and the explicit icon tint preserve
        // the product's dynamic light/dark tones without replacing the native
        // query and IME flow.
        int searchTextId = getResources().getIdentifier(
                "search_src_text", "id", "android");
        if (searchTextId != 0) {
            View candidate = appSearch.findViewById(searchTextId);
            if (candidate instanceof TextView) {
                TextView searchText = (TextView) candidate;
                searchText.setTextSize(16);
                searchText.setTextColor(palette.primaryText);
                searchText.setHintTextColor(palette.secondaryText);
                searchText.setSingleLine(true);
                searchText.setBackgroundColor(Color.TRANSPARENT);
                searchText.setPaddingRelative(0, 0, 0, 0);
            }
        }
        styleSearchIcon("search_mag_icon", "phosphor_magnifying_glass_bold");
        styleSearchIcon("search_close_btn", "phosphor_x_bold");
    }

    /**
     * SearchView exposes public drawable attributes but no public icon-tint
     * attribute.  Keep the public style as the source of the Phosphor assets,
     * then apply the runtime dynamic tone to the two rendered ImageViews.
     */
    private void styleSearchIcon(String frameworkIdName, String drawableName) {
        int frameworkId = getResources().getIdentifier(
                frameworkIdName, "id", "android");
        int drawableId = getResources().getIdentifier(
                drawableName, "drawable", getPackageName());
        if (frameworkId == 0 || drawableId == 0) return;
        View candidate = appSearch.findViewById(frameworkId);
        if (!(candidate instanceof ImageView)) return;
        Drawable icon = getResources().getDrawable(drawableId, getTheme()).mutate();
        icon.setTintList(ColorStateList.valueOf(palette.secondaryText));
        ((ImageView) candidate).setImageDrawable(icon);
    }

    private void configureSystemBars() {
        getWindow().setDecorFitsSystemWindows(true);
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        getWindow().setStatusBarColor(palette.background);
        getWindow().setNavigationBarColor(palette.background);
        int flags = getWindow().getDecorView().getSystemUiVisibility();
        flags &= ~(View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                | View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
        if (palette.isDark()) {
            flags &= ~View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR;
            flags &= ~View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
        } else {
            flags |= View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR;
            flags |= View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
        }
        getWindow().getDecorView().setSystemUiVisibility(flags);
    }

    private View buildTopBar() {
        LinearLayout bar = horizontalRow();
        bar.setGravity(Gravity.CENTER_VERTICAL);
        boolean denseLargeText = compactLayout && largeTextLayout;
        bar.setPaddingRelative(0, 0, 0, dp(denseLargeText ? 4 : (compactLayout ? 8 : 14)));
        ImageView mark = new ImageView(this);
        mark.setImageDrawable(getApplicationInfo().loadIcon(getPackageManager()));
        mark.setScaleType(ImageView.ScaleType.CENTER_INSIDE);
        mark.setContentDescription("MeoMeo Root");
        mark.setFocusable(false);
        LinearLayout.LayoutParams markParams = new LinearLayout.LayoutParams(
                dp(denseLargeText ? 32 : 48), dp(denseLargeText ? 32 : 48));
        markParams.setMarginEnd(dp(denseLargeText ? 8 : 12));
        bar.addView(mark, markParams);
        LinearLayout copy = verticalColumn();
        TextView title = text("MeoMeo Root", compactLayout ? 20 : 22, palette.primaryText);
        title.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        if (denseLargeText) {
            // The subtitle is useful in the regular layout, but at 2x text in
            // a 225dp-high window it consumes the first viewport without
            // adding information beyond the title and activity label.
            title.setContentDescription("MeoMeo Root, App permissions");
        }
        copy.addView(title);
        if (!denseLargeText) {
            copy.addView(text("App permissions", compactLayout ? 12 : 13,
                    palette.secondaryText));
        }
        bar.addView(copy, new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1f));
        return bar;
    }

    private LinearLayout horizontalRow() {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        return row;
    }

    private LinearLayout verticalColumn() {
        LinearLayout column = new LinearLayout(this);
        column.setOrientation(LinearLayout.VERTICAL);
        return column;
    }

    private LinearLayout surfaceCard() {
        LinearLayout card = verticalColumn();
        // Keep sections on one tonal surface. Repeated outlines made the
        // permissions screen read as a stack of legacy cards.
        card.setBackground(round(palette.surfaceVariant,
                dp(MeoMeoDesignTokens.surfaceRadiusDp(compactLayout))));
        card.setElevation(0f);
        return card;
    }

    /**
     * The manager is commonly shown in a wide, medium-height emulator window.
     * Use the available window height, rather than a device-type check, to
     * keep the app list in view while retaining the same controls and order.
     * Android's 48dp interaction target remains unchanged in this mode.
     */
    private boolean isCompactWindow() {
        Configuration configuration = getResources().getConfiguration();
        if (configuration.screenHeightDp <= 0) {
            return configuration.orientation == Configuration.ORIENTATION_LANDSCAPE;
        }
        return configuration.screenHeightDp <= 640;
    }

    private boolean isLargeTextLayout() {
        return getResources().getConfiguration().fontScale >= 1.3f;
    }

    private boolean shouldDeferVerboseStatus() {
        return compactLayout && largeTextLayout;
    }

    private LinearLayout.LayoutParams sectionParams(int topMarginDp) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        params.topMargin = dp(topMarginDp);
        return params;
    }

    private LinearLayout.LayoutParams buttonParams() {
        // Let the native Button measure its label. A fixed 88dp width clips
        // text when the user increases the system font scale.
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        params.gravity = Gravity.CENTER_VERTICAL;
        params.setMarginStart(dp(10));
        return params;
    }

    private boolean notificationsDisabled() {
        if (Build.VERSION.SDK_INT < 33) return false;
        return checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED;
    }

    private void updateNotificationRecoveryVisibility() {
        if (notificationRecovery == null) return;
        notificationRecovery.setVisibility(notificationsDisabled() ? View.VISIBLE : View.GONE);
    }

    private void openNotificationSettings() {
        Intent intent = new Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, getPackageName());
        try {
            startActivity(intent);
        } catch (RuntimeException error) {
            try {
                startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.parse("package:" + getPackageName())));
            } catch (RuntimeException fallbackError) {
                Toast.makeText(this, "Open Android Settings to allow MeoMeo Root notifications.",
                        Toast.LENGTH_LONG).show();
            }
        }
    }

    private void refreshStatus() {
        if (destroyed || busy) return;
        setBusy(true);
        executor.execute(() -> {
            CommandResult result = run(new String[]{SU, "--status"});
            RootStatus rootStatus = null;
            String failure = null;
            if (result.exitCode == 0) {
                try {
                    rootStatus = RootStatus.parse(result.output);
                } catch (JSONException error) {
                    failure = "The root service returned an invalid status: " + error.getMessage();
                }
            } else {
                failure = cleanOutput(result.output, "Root service unavailable");
            }
            final RootStatus parsedStatus = rootStatus;
            final String parsedFailure = failure;
            final List<InstalledApp> apps = loadInstalledApps();
            postToMain(() -> {
                setBusy(false);
                if (parsedStatus == null) {
                    applyFailure(parsedFailure == null ? "Root service unavailable" : parsedFailure);
                } else {
                    renderStatus(parsedStatus, apps);
                }
            });
        });
    }

    private List<InstalledApp> loadInstalledApps() {
        List<InstalledApp> apps = new ArrayList<>();
        appsSummaryFailure = null;
        try {
            PackageManager packageManager = getPackageManager();
            Set<String> launchablePackages = new HashSet<>();
            Intent launcherIntent = new Intent(Intent.ACTION_MAIN);
            launcherIntent.addCategory(Intent.CATEGORY_LAUNCHER);
            List<ResolveInfo> launchable = packageManager.queryIntentActivities(
                    launcherIntent, PackageManager.MATCH_ALL);
            for (ResolveInfo info : launchable) {
                if (info != null && info.activityInfo != null
                        && info.activityInfo.packageName != null) {
                    launchablePackages.add(info.activityInfo.packageName);
                }
            }
            List<ApplicationInfo> installed = packageManager.getInstalledApplications(
                    PackageManager.GET_META_DATA);
            for (ApplicationInfo info : installed) {
                if (info == null || info.uid < Process.FIRST_APPLICATION_UID
                        || getPackageName().equals(info.packageName)) {
                    continue;
                }
                CharSequence label = packageManager.getApplicationLabel(info);
                String name = label == null ? "" : label.toString().trim();
                if (name.isEmpty()) name = info.packageName;
                Drawable icon;
                try {
                    icon = packageManager.getApplicationIcon(info);
                } catch (RuntimeException error) {
                    icon = getDrawable(android.R.drawable.sym_def_app_icon);
                }
                boolean system = (info.flags & ApplicationInfo.FLAG_SYSTEM) != 0;
                apps.add(new InstalledApp(name, info.packageName, info.uid, icon, system,
                        launchablePackages.contains(info.packageName)));
            }
        } catch (RuntimeException error) {
            // The root screen still shows the daemon status if package discovery
            // is unavailable. No placeholder application is fabricated.
            Log.e(TAG, "Unable to enumerate installed apps", error);
            appsSummaryFailure = "Couldn't load installed apps. Try again.";
        }
        Collections.sort(apps, Comparator
                .comparing((InstalledApp app) -> app.name.toLowerCase(java.util.Locale.ROOT))
                .thenComparing(app -> app.packageName));
        return apps;
    }

    private void renderStatus(RootStatus status, List<InstalledApp> apps) {
        currentStatus = status;
        installedApps = apps == null ? Collections.emptyList() : apps;
        updating = true;
        rootSwitch.setChecked(status.enabled);
        updating = false;
        rootSwitch.setEnabled(!busy);
        boolean visible = status.enabled && status.rootVisible;
        statusIndicator.setBackground(round(status.enabled
                ? (visible ? palette.success : palette.warning)
                : palette.neutralIndicator, dp(99)));
        String statusMessage = status.enabled
                ? (status.rootVisible ? "Approved apps can request root." :
                "Service is on, but root is unavailable.")
                : "Root access is off.";
        boolean deferDetails = shouldDeferVerboseStatus() && visible;
        statusEyebrow.setText(deferDetails ? "ROOT SERVICE"
                : (status.enabled ? (visible ? "Service ready" : "Root unavailable")
                : "Service off"));
        state.setText(deferDetails ? "Service ready" : statusMessage);
        state.setContentDescription((visible ? "Service ready. " : "") + statusMessage);
        if (statusDetail != null) {
            statusDetail.setText(statusMessage);
            statusDetail.setVisibility(deferDetails ? View.VISIBLE : View.GONE);
            statusDetail.setContentDescription("Root service details. " + statusMessage);
        }
        if (rootAccessDetail != null) {
            rootAccessDetail.setText(status.enabled
                    ? (visible ? "Apps still need approval." : "Root is unavailable to apps.")
                    : "Turn on access before approving an app.");
        }
        renderCurrentApps();
    }

    private void renderCurrentApps() {
        if (currentStatus != null) renderApps(currentStatus, installedApps);
    }

    private void renderApps(RootStatus status, List<InstalledApp> apps) {
        appsContainer.removeAllViews();
        if (appsSummaryFailure != null) {
            appsSummary.setText(appsSummaryFailure);
            appsSummaryFailure = null;
            renderEmptyState("Apps are unavailable", "Try refreshing after the root service responds.",
                    null);
            return;
        }
        Map<Integer, List<InstalledApp>> allGroups = new HashMap<>();
        for (InstalledApp app : apps) {
            List<InstalledApp> group = allGroups.get(app.uid);
            if (group == null) {
                group = new ArrayList<>();
                allGroups.put(app.uid, group);
            }
            group.add(app);
        }
        Set<Integer> includedUids = new HashSet<>();
        String query = appQuery.toLowerCase(java.util.Locale.ROOT);
        for (InstalledApp app : apps) {
            boolean granted = status.grantedUids.contains(app.uid);
            boolean visibleByDefault = showSystemApps || app.launchable || granted;
            // Keep non-launchable/system packages out of the default list, but
            // make them searchable.  Search is an explicit user action and
            // must be able to find a hidden service/package without making the
            // entire system-app catalog permanently noisy.
            boolean matchesSearch = query.isEmpty() || matchesAppQuery(app, query);
            if (query.isEmpty()) {
                if (visibleByDefault) includedUids.add(app.uid);
            } else if (matchesSearch) {
                includedUids.add(app.uid);
            }
        }

        Map<Integer, List<InstalledApp>> grouped = new HashMap<>();
        for (Integer uid : includedUids) {
            List<InstalledApp> group = allGroups.get(uid);
            if (group != null) grouped.put(uid, group);
        }
        List<Integer> uids = new ArrayList<>(grouped.keySet());
        // Keep one row per UID, but order rows by the same human-facing app
        // name used by the package list. Shared-UID semantics remain intact.
        Collections.sort(uids, (left, right) -> {
            InstalledApp leftApp = grouped.get(left).get(0);
            InstalledApp rightApp = grouped.get(right).get(0);
            int byName = leftApp.name.compareToIgnoreCase(rightApp.name);
            if (byName != 0) return byName;
            int byPackage = leftApp.packageName.compareToIgnoreCase(rightApp.packageName);
            if (byPackage != 0) return byPackage;
            return Integer.compare(left, right);
        });
        int visibleCount = 0;
        for (Integer uid : uids) visibleCount += grouped.get(uid).size();
        String summary = getResources().getQuantityString(
                R.plurals.root_app_count, visibleCount, visibleCount)
                + "  ·  " + getResources().getQuantityString(
                R.plurals.root_uid_count, uids.size(), uids.size())
                + "  ·  " + getResources().getQuantityString(
                R.plurals.root_grant_count, status.grantedUids.size(),
                status.grantedUids.size());
        String searchScope = !query.isEmpty() && !showSystemApps
                ? "  ·  Search includes system apps" : "";
        appsSummary.setText(summary + (showSystemApps ? "  ·  System apps shown" : "")
                + searchScope);
        for (Integer uid : uids) {
            List<InstalledApp> group = grouped.get(uid);
            if (group == null || group.isEmpty()) continue;
            renderAppGroup(status, uid, group);
        }
        // Keep an orphaned persisted grant visible until the daemon confirms
        // that it has been revoked. This is an actual daemon UID, not a
        // fabricated application row, and gives the user a recovery action if
        // a package-removal broadcast was missed.
        List<Integer> grantedUids = new ArrayList<>(status.grantedUids);
        Collections.sort(grantedUids);
        if (query.isEmpty()) {
            for (Integer uid : grantedUids) {
                if (!allGroups.containsKey(uid)) renderOrphanGrant(status, uid);
            }
        }
        if (uids.isEmpty() && appsContainer.getChildCount() == 0) {
            if (query.isEmpty()) {
                renderEmptyState("No launchable apps found", showSystemApps
                        ? "No installed app is available in this profile." :
                        "Open More to show system apps.", null);
            } else {
                renderEmptyState("No apps match your search",
                        "Searches app names, packages, UIDs, and hidden system apps.",
                        () -> {
                            appSearch.setQuery("", true);
                            appSearch.requestFocus();
                        });
            }
        }
    }

    private boolean matchesAppQuery(InstalledApp app, String query) {
        return app.name.toLowerCase(java.util.Locale.ROOT).contains(query)
                || app.packageName.toLowerCase(java.util.Locale.ROOT).contains(query)
                || Integer.toString(app.uid).contains(query);
    }

    private void renderEmptyState(String title, String detail, final Runnable action) {
        LinearLayout empty = surfaceCard();
        empty.setPaddingRelative(dp(16), dp(16), dp(16), dp(16));
        TextView titleView = text(title, 15, palette.primaryText);
        titleView.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        empty.addView(titleView);
        TextView detailView = text(detail, 13, palette.secondaryText);
        detailView.setPaddingRelative(0, dp(4), 0, 0);
        empty.addView(detailView);
        if (action != null) {
            Button clear = actionButton("Clear search", true);
            clear.setOnClickListener(view -> action.run());
            LinearLayout.LayoutParams button = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            button.topMargin = dp(10);
            empty.addView(clear, button);
        }
        appsContainer.addView(empty, sectionParams(0));
    }

    private void renderAppGroup(RootStatus status, int uid, List<InstalledApp> group) {
        LinearLayout row = largeTextLayout ? verticalColumn() : horizontalRow();
        row.setGravity(largeTextLayout ? Gravity.START : Gravity.CENTER_VERTICAL);
        row.setPaddingRelative(dp(MeoMeoDesignTokens.cardPaddingDp(compactLayout)),
                dp(9), dp(MeoMeoDesignTokens.cardPaddingDp(compactLayout) - 2), dp(9));
        row.setBackground(makeRowBackground());
        row.setFocusable(true);
        row.setFocusableInTouchMode(true);

        InstalledApp first = group.get(0);
        ImageView icon = new ImageView(this);
        icon.setImageDrawable(first.icon);
        icon.setScaleType(ImageView.ScaleType.CENTER_INSIDE);
        icon.setContentDescription(first.name + " icon");
        LinearLayout.LayoutParams iconParams = new LinearLayout.LayoutParams(dp(44), dp(44));
        iconParams.setMarginEnd(dp(largeTextLayout ? 0 : 10));
        if (largeTextLayout) iconParams.bottomMargin = dp(8);
        row.addView(icon, iconParams);

        LinearLayout details = verticalColumn();
        details.setLayoutParams(largeTextLayout
                ? new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT)
                : new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f));

        StringBuilder labels = new StringBuilder();
        StringBuilder packages = new StringBuilder();
        for (int index = 0; index < group.size(); index++) {
            InstalledApp app = group.get(index);
            if (index > 0) {
                labels.append(", ");
                packages.append(", ");
            }
            labels.append(app.name);
            packages.append(app.packageName);
        }
        TextView name = text(labels.toString(), 15, palette.primaryText);
        name.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        name.setSingleLine(false);
        name.setHorizontallyScrolling(false);
        name.setMaxLines(Integer.MAX_VALUE);
        name.setEllipsize(null);
        details.addView(name);
        boolean granted = status.grantedUids.contains(uid);
        String uidSummary = "UID " + uid
                + (group.size() > 1 ? "  ·  shared by " + group.size() + " apps" : "");
        details.addView(text(uidSummary, 12, palette.secondaryText));
        if (showAppDetails) {
            TextView packageText = text(packages.toString(), 12, palette.tertiaryText);
            packageText.setSingleLine(false);
            packageText.setHorizontallyScrolling(false);
            packageText.setMaxLines(Integer.MAX_VALUE);
            packageText.setEllipsize(null);
            packageText.setPaddingRelative(0, dp(3), 0, 0);
            details.addView(packageText);
        }
        String grantSummary;
        if (!granted) {
            grantSummary = "Root access not granted.";
        } else if (!status.enabled) {
            grantSummary = "Root grant saved for this UID; service is off.";
        } else if (!status.rootVisible) {
            grantSummary = "Root grant saved for this UID; root is unavailable.";
        } else {
            grantSummary = "Root access granted.";
        }
        row.setContentDescription(labels + ". " + uidSummary + ". Packages: " + packages
                + " " + grantSummary);
        row.addView(details);

        Button action = actionButton(granted ? "Revoke" : "Grant", granted);
        String actionDescription;
        if (!granted) {
            actionDescription = "Grant root access to UID " + uid;
        } else if (!status.enabled) {
            actionDescription = "Revoke saved root grant from UID " + uid
                    + "; service is off";
        } else if (!status.rootVisible) {
            actionDescription = "Revoke saved root grant from UID " + uid
                    + "; root is unavailable";
        } else {
            actionDescription = "Revoke root access from UID " + uid;
        }
        action.setContentDescription(actionDescription);
        action.setEnabled(!busy && status.daemonAvailable);
        action.setOnClickListener(view -> updateUidGrant(uid, !granted));
        LinearLayout.LayoutParams actionParams = buttonParams();
        if (largeTextLayout) {
            actionParams.setMarginStart(0);
            actionParams.topMargin = dp(8);
            actionParams.gravity = Gravity.START;
        }
        row.addView(action, actionParams);

        LinearLayout.LayoutParams rowParams = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        rowParams.bottomMargin = dp(2);
        appsContainer.addView(row, rowParams);
    }

    private void renderOrphanGrant(RootStatus status, int uid) {
        LinearLayout row = largeTextLayout ? verticalColumn() : horizontalRow();
        row.setGravity(largeTextLayout ? Gravity.START : Gravity.CENTER_VERTICAL);
        row.setPaddingRelative(dp(10), dp(9), dp(8), dp(9));
        row.setBackground(round(palette.warningContainer,
                dp(MeoMeoDesignTokens.ROW_RADIUS_DP)));

        View warningIndicator = new View(this);
        warningIndicator.setBackground(round(palette.warningText, dp(99)));
        warningIndicator.setContentDescription("Warning");
        LinearLayout.LayoutParams indicatorParams = new LinearLayout.LayoutParams(dp(12), dp(12));
        indicatorParams.gravity = Gravity.TOP;
        indicatorParams.topMargin = dp(5);
        indicatorParams.setMarginEnd(dp(largeTextLayout ? 0 : 14));
        if (largeTextLayout) indicatorParams.bottomMargin = dp(8);
        row.addView(warningIndicator, indicatorParams);

        LinearLayout details = verticalColumn();
        details.setLayoutParams(largeTextLayout
                ? new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT)
                : new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f));
        TextView name = text("Root grant with no installed app", 15, palette.primaryText);
        name.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        details.addView(name);
        details.addView(text("UID " + uid + " • no installed app uses this UID", 12,
                palette.warningText));
        details.addView(text("The grant stays here so you can revoke it.", 12,
                palette.warningText));
        row.addView(details);

        Button action = actionButton("Revoke", true);
        action.setContentDescription("Revoke root for uninstalled UID " + uid);
        action.setEnabled(!busy && status.daemonAvailable);
        action.setOnClickListener(view -> updateUidGrant(uid, false));
        LinearLayout.LayoutParams actionParams = buttonParams();
        if (largeTextLayout) {
            actionParams.setMarginStart(0);
            actionParams.topMargin = dp(8);
            actionParams.gravity = Gravity.START;
        }
        row.addView(action, actionParams);

        LinearLayout.LayoutParams rowParams = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        rowParams.bottomMargin = dp(6);
        appsContainer.addView(row, rowParams);
    }

    private void showAppMenu() {
        if (busy || appMenu == null || !appMenu.isEnabled()) return;
        PopupMenu menu = new PopupMenu(this, appMenu);
        android.view.MenuItem systemApps = menu.getMenu().add("Show system apps");
        systemApps.setCheckable(true);
        systemApps.setChecked(showSystemApps);
        android.view.MenuItem packageDetails = menu.getMenu().add("Show package details");
        packageDetails.setCheckable(true);
        packageDetails.setChecked(showAppDetails);
        android.view.MenuItem serviceDetails = null;
        if (shouldDeferVerboseStatus()) {
            serviceDetails = menu.getMenu().add("Show service details");
            serviceDetails.setCheckable(true);
            serviceDetails.setChecked(showStatusDetails);
        }
        menu.getMenu().add("Refresh app list");
        final android.view.MenuItem deferredServiceDetails = serviceDetails;
        menu.setOnMenuItemClickListener(item -> {
            if (item == systemApps) {
                showSystemApps = !showSystemApps;
                systemApps.setChecked(showSystemApps);
                renderCurrentApps();
                return true;
            }
            if (item == packageDetails) {
                showAppDetails = !showAppDetails;
                packageDetails.setChecked(showAppDetails);
                renderCurrentApps();
                return true;
            }
            if (item == deferredServiceDetails) {
                showStatusDetails = !showStatusDetails;
                if (deferredServiceDetails != null) {
                    deferredServiceDetails.setChecked(showStatusDetails);
                }
                applyStatusDetailsVisibility();
                return true;
            }
            refreshStatus();
            return true;
        });
        menu.show();
    }

    private void applyStatusDetailsVisibility() {
        if (statusDetailsCard == null) return;
        statusDetailsCard.setVisibility(showStatusDetails ? View.VISIBLE : View.GONE);
        statusDetailsCard.setContentDescription(showStatusDetails
                ? "Root service details expanded"
                : "Root service details collapsed. Open More to show details");
    }

    private void updateRoot(boolean enabled) {
        updating = true;
        setBusy(true);
        state.setText(enabled ? "Enabling root service…" : "Disabling root service…");
        executor.execute(() -> {
            CommandResult result = run(new String[]{SU, "--rootctl", enabled ? "enable" : "disable"});
            if (result.exitCode != 0) {
                postToMain(() -> {
                    // Roll the visual toggle back while its listener is
                    // suppressed. Otherwise a rejected request recursively
                    // submits the inverse request.
                    updating = true;
                    rootSwitch.setChecked(!enabled);
                    updating = false;
                    setBusy(false);
                    applyFailure("Couldn't change root service: "
                            + cleanOutput(result.output, "request rejected"));
                    Toast.makeText(this, "The root service rejected the change", Toast.LENGTH_SHORT).show();
                });
                return;
            }
            postToMain(() -> {
                updating = false;
                setBusy(false);
                refreshStatus();
            });
        });
    }

    private void updateUidGrant(int uid, boolean grant) {
        if (busy) return;
        setBusy(true);
        state.setText((grant ? "Granting" : "Revoking")
                + (grant ? " root to UID " : " root from UID ") + uid + "…");
        executor.execute(() -> {
            CommandResult result = run(new String[]{SU, "--rootctl", grant ? "grant" : "revoke",
                    Integer.toString(uid)});
            postToMain(() -> {
                setBusy(false);
                if (result.exitCode != 0) {
                    applyFailure((grant ? "Couldn't grant root: " : "Couldn't revoke root: ")
                            + cleanOutput(result.output, "request rejected"));
                    Toast.makeText(this, "The root service rejected the UID change", Toast.LENGTH_SHORT).show();
                } else {
                    refreshStatus();
                }
            });
        });
    }

    private void runRootTest() {
        if (busy) return;
        testOutput.setText("Testing /system/bin/su -c id…");
        setBusy(true);
        executor.execute(() -> {
            CommandResult result = run(new String[]{SU, "-c", "id"});
            postToMain(() -> {
                setBusy(false);
                testOutput.setText((result.exitCode == 0 ? "Result: " : "Root access test failed: ")
                        + cleanOutput(result.output, "No output"));
            });
        });
    }

    private void applyFailure(String message) {
        statusEyebrow.setText("Root unavailable");
        state.setText(message);
        state.setContentDescription(message);
        if (statusDetail != null) {
            statusDetail.setText("");
            statusDetail.setVisibility(View.GONE);
        }
        appsContainer.removeAllViews();
        appsSummary.setText("Root service unavailable");
        renderEmptyState("Couldn’t reach the root service", message,
                this::refreshStatus);
    }

    private void setBusy(boolean value) {
        busy = value;
        if (rootSwitch != null) rootSwitch.setEnabled(!value);
        if (appMenu != null) appMenu.setEnabled(!value);
        if (rootTestButton != null) rootTestButton.setEnabled(!value);
        if (appsContainer != null) {
            for (int index = 0; index < appsContainer.getChildCount(); index++) {
                setActionsEnabled(appsContainer.getChildAt(index), !value);
            }
        }
    }

    private void setActionsEnabled(View view, boolean enabled) {
        if (view instanceof Button) {
            view.setEnabled(enabled);
            return;
        }
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup) view;
            for (int index = 0; index < group.getChildCount(); index++) {
                setActionsEnabled(group.getChildAt(index), enabled);
            }
        }
    }

    private void postToMain(Runnable action) {
        if (destroyed || Thread.currentThread().isInterrupted()) return;
        mainHandler.post(() -> {
            if (!destroyed) action.run();
        });
    }

    private CommandResult run(String[] command) {
        java.lang.Process process = null;
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        boolean truncated = false;
        int exitCode = 125;
        try {
            process = new ProcessBuilder(command).redirectErrorStream(true).start();
            synchronized (processLock) {
                activeProcess = process;
            }
            InputStream stream = process.getInputStream();
            long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(COMMAND_TIMEOUT_MS);
            byte[] buffer = new byte[4096];
            while (!Thread.currentThread().isInterrupted()) {
                if (stream.available() > 0) {
                    int count = stream.read(buffer);
                    if (count < 0) break;
                    int remaining = MAX_COMMAND_OUTPUT - output.size();
                    if (remaining > 0) output.write(buffer, 0, Math.min(count, remaining));
                    if (count > remaining) truncated = true;
                    continue;
                }
                if (!process.isAlive()) {
                    int count;
                    while ((count = stream.read(buffer)) >= 0) {
                        int remaining = MAX_COMMAND_OUTPUT - output.size();
                        if (remaining > 0) output.write(buffer, 0, Math.min(count, remaining));
                        if (count > remaining) truncated = true;
                    }
                    exitCode = process.exitValue();
                    break;
                }
                if (System.nanoTime() >= deadline) {
                    process.destroyForcibly();
                    process.waitFor(500, TimeUnit.MILLISECONDS);
                    appendOutput(output, "command timed out\n");
                    break;
                }
                Thread.sleep(20L);
            }
            if (Thread.currentThread().isInterrupted()) {
                process.destroyForcibly();
                appendOutput(output, "command cancelled\n");
            }
        } catch (IOException error) {
            appendOutput(output, error.getMessage() == null ? error.toString() : error.getMessage());
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            if (process != null) process.destroyForcibly();
            appendOutput(output, "command cancelled\n");
        } finally {
            synchronized (processLock) {
                if (activeProcess == process) activeProcess = null;
            }
            if (process != null) process.destroy();
        }
        String value = new String(output.toByteArray(), StandardCharsets.UTF_8);
        if (truncated) value += "\n[output truncated]";
        return new CommandResult(exitCode, value);
    }

    private static void appendOutput(ByteArrayOutputStream output, String value) {
        byte[] bytes = value.getBytes(StandardCharsets.UTF_8);
        output.write(bytes, 0, bytes.length);
    }

    private static String cleanOutput(String output, String fallback) {
        String value = output == null ? "" : output.trim();
        return value.isEmpty() ? fallback : value;
    }

    private Button actionButton(String label, boolean tonal) {
        Button button = new Button(this);
        button.setText(label);
        button.setTextSize(14);
        button.setTextColor(new ColorStateList(
                new int[][] {
                        new int[] {-android.R.attr.state_enabled},
                        new int[] {}
                },
                new int[] {palette.disabledText, tonal ? palette.primary : palette.onPrimary}));
        button.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        button.setAllCaps(false);
        button.setGravity(Gravity.CENTER);
        // The native text measurement already grows this control when the
        // user's font scale requires it. A 76dp minimum makes every compact
        // action consume a full extra row at fontScale 2 even when its label
        // fits in the regular 48dp accessibility target.
        button.setMinHeight(dp(MeoMeoDesignTokens.MIN_TARGET_DP));
        button.setMinWidth(dp(80));
        button.setSingleLine(false);
        button.setMaxLines(Integer.MAX_VALUE);
        button.setEllipsize(null);
        button.setHorizontallyScrolling(false);
        button.setPaddingRelative(dp(MeoMeoDesignTokens.cardPaddingDp(compactLayout)), dp(6),
                dp(MeoMeoDesignTokens.cardPaddingDp(compactLayout)), dp(6));
        button.setBackground(buttonBackground(tonal));
        button.setFocusable(true);
        button.setContentDescription(label);
        return button;
    }

    private Drawable buttonBackground(boolean tonal) {
        int normal = tonal ? palette.primaryContainer : palette.primary;
        int pressed = tonal ? palette.primaryContainerPressed : palette.primaryPressed;
        int focused = tonal ? palette.primaryContainerFocused : palette.primaryFocused;
        StateListDrawable states = new StateListDrawable();
        states.addState(new int[]{-android.R.attr.state_enabled},
                round(tonal ? palette.disabledContainer : palette.disabledContainer,
                        dp(MeoMeoDesignTokens.controlRadiusDp(compactLayout)),
                        tonal ? palette.disabledText : palette.disabledText));
        states.addState(new int[]{android.R.attr.state_pressed},
                round(pressed, dp(MeoMeoDesignTokens.controlRadiusDp(compactLayout)),
                        tonal ? palette.primary : palette.primaryContainer));
        states.addState(new int[]{android.R.attr.state_focused},
                round(focused, dp(MeoMeoDesignTokens.controlRadiusDp(compactLayout)), palette.primary));
        states.addState(new int[]{}, round(normal,
                dp(MeoMeoDesignTokens.controlRadiusDp(compactLayout)), tonal ? palette.primary : normal));
        return new RippleDrawable(ColorStateList.valueOf(rippleColor(tonal
                ? palette.primary : palette.onPrimary)), states,
                round(Color.WHITE, dp(MeoMeoDesignTokens.controlRadiusDp(compactLayout))));
    }

    private int rippleColor(int source) {
        return Color.argb(42, Color.red(source), Color.green(source), Color.blue(source));
    }

    private Drawable makeRowBackground() {
        StateListDrawable states = new StateListDrawable();
        states.addState(new int[]{android.R.attr.state_focused},
                round(palette.surfaceFocused, dp(MeoMeoDesignTokens.ROW_RADIUS_DP)));
        states.addState(new int[]{android.R.attr.state_pressed},
                round(palette.surfaceFocused, dp(MeoMeoDesignTokens.ROW_RADIUS_DP)));
        // appsContainer supplies the grouped-list tone; default rows remain
        // flat while keyboard/touch focus remains visibly highlighted.
        states.addState(new int[]{}, round(Color.TRANSPARENT, 0));
        return states;
    }

    private ColorStateList switchThumbTint() {
        int[][] states = new int[][] {
                new int[] {-android.R.attr.state_enabled},
                new int[] {android.R.attr.state_checked},
                new int[] {}
        };
        int[] colors = new int[] {palette.disabledText, palette.primary, palette.outline};
        return new ColorStateList(states, colors);
    }

    private ColorStateList switchTrackTint() {
        int[][] states = new int[][] {
                new int[] {-android.R.attr.state_enabled},
                new int[] {android.R.attr.state_checked},
                new int[] {}
        };
        int[] colors = new int[] {palette.disabledContainer, palette.primaryContainer,
                palette.outlineSubtle};
        return new ColorStateList(states, colors);
    }

    private MeoMeoContinuousCornerDrawable round(int fill, int radius) {
        return round(fill, radius, Color.TRANSPARENT);
    }

    private MeoMeoContinuousCornerDrawable round(int fill, int radius, int stroke) {
        return MeoMeoContinuousCornerDrawable.create(fill, radius, stroke,
                stroke == Color.TRANSPARENT ? 0f : dp(1));
    }

    private TextView text(String value, int size, int color) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(size);
        view.setTextColor(color);
        // Text content follows the guest's locale direction. Explicit start
        // alignment also keeps dynamically-created headings and empty states
        // consistent with native Android RTL layout behavior.
        view.setTextAlignment(View.TEXT_ALIGNMENT_VIEW_START);
        view.setGravity(Gravity.START | Gravity.TOP);
        return view;
    }

    private int dp(int value) {
        return MeoMeoDensity.dp(getResources(), value);
    }

    private static final class Palette {
        final int background;
        final int surface;
        final int surfaceVariant;
        final int surfaceFocused;
        final int primary;
        final int primaryPressed;
        final int primaryFocused;
        final int primaryContainer;
        final int primaryContainerPressed;
        final int primaryContainerFocused;
        final int onPrimary;
        final int primaryText;
        final int secondaryText;
        final int tertiaryText;
        final int outline;
        final int outlineSubtle;
        final int neutralIndicator;
        final int success;
        final int warning;
        final int warningContainer;
        final int warningText;
        final int disabledContainer;
        final int disabledText;
        private final boolean dark;

        private Palette(Context context, boolean dark) {
            this.dark = dark;
            if (dark) {
                background = color(context, "system_neutral1_900", Color.rgb(18, 18, 22));
                surface = color(context, "system_neutral1_800", Color.rgb(30, 30, 36));
                surfaceVariant = color(context, "system_neutral2_800", Color.rgb(38, 38, 46));
                surfaceFocused = color(context, "system_neutral2_700", Color.rgb(48, 48, 58));
                primary = color(context, "system_accent1_200", Color.rgb(201, 190, 255));
                primaryPressed = color(context, "system_accent1_300", Color.rgb(178, 166, 232));
                primaryFocused = color(context, "system_accent1_100", Color.rgb(220, 211, 255));
                primaryContainer = color(context, "system_accent1_700", Color.rgb(70, 60, 106));
                primaryContainerPressed = color(context, "system_accent1_600", Color.rgb(88, 76, 126));
                primaryContainerFocused = color(context, "system_accent1_800", Color.rgb(96, 84, 138));
                onPrimary = color(context, "system_accent1_900", Color.rgb(42, 35, 68));
                primaryText = color(context, "system_neutral1_100", Color.rgb(240, 237, 247));
                secondaryText = color(context, "system_neutral2_200", Color.rgb(202, 198, 211));
                tertiaryText = color(context, "system_neutral2_300", Color.rgb(168, 164, 178));
                outline = color(context, "system_neutral2_500", Color.rgb(124, 120, 135));
                outlineSubtle = color(context, "system_neutral2_700", Color.rgb(75, 73, 84));
                neutralIndicator = color(context, "system_neutral1_400", Color.rgb(150, 148, 160));
                success = Color.rgb(126, 217, 170);
                warning = Color.rgb(255, 202, 125);
                warningContainer = color(context, "system_accent3_800", Color.rgb(76, 55, 28));
                warningText = Color.rgb(255, 220, 165);
                disabledContainer = Color.rgb(57, 56, 63);
                disabledText = Color.rgb(144, 141, 151);
            } else {
                background = color(context, "system_neutral1_10", Color.rgb(248, 247, 252));
                surface = color(context, "system_neutral1_0", Color.WHITE);
                surfaceVariant = color(context, "system_neutral2_10", Color.rgb(246, 243, 250));
                surfaceFocused = color(context, "system_neutral2_50", Color.rgb(239, 235, 248));
                primary = color(context, "system_accent1_600", Color.rgb(82, 61, 140));
                primaryPressed = color(context, "system_accent1_700", Color.rgb(67, 48, 119));
                primaryFocused = color(context, "system_accent1_500", Color.rgb(105, 82, 164));
                primaryContainer = color(context, "system_accent1_100", Color.rgb(234, 222, 255));
                primaryContainerPressed = color(context, "system_accent1_200", Color.rgb(219, 204, 246));
                primaryContainerFocused = color(context, "system_accent1_50", Color.rgb(244, 236, 255));
                onPrimary = color(context, "system_accent1_0", Color.WHITE);
                primaryText = color(context, "system_neutral1_1000", Color.rgb(31, 29, 36));
                secondaryText = color(context, "system_neutral2_700", Color.rgb(88, 84, 96));
                tertiaryText = color(context, "system_neutral2_600", Color.rgb(111, 106, 120));
                outline = color(context, "system_neutral2_300", Color.rgb(190, 184, 199));
                outlineSubtle = color(context, "system_neutral2_100", Color.rgb(225, 222, 231));
                neutralIndicator = color(context, "system_neutral1_500", Color.rgb(139, 135, 148));
                success = Color.rgb(38, 126, 83);
                warning = Color.rgb(151, 93, 0);
                warningContainer = color(context, "system_accent3_50", Color.rgb(255, 237, 207));
                warningText = Color.rgb(112, 67, 0);
                disabledContainer = Color.rgb(232, 229, 235);
                disabledText = Color.rgb(145, 141, 151);
            }
        }

        static Palette from(Context context) {
            int mode = context.getResources().getConfiguration().uiMode
                    & Configuration.UI_MODE_NIGHT_MASK;
            return new Palette(context, mode == Configuration.UI_MODE_NIGHT_YES);
        }

        private static int color(Context context, String name, int fallback) {
            int id = context.getResources().getIdentifier(name, "color", "android");
            if (id == 0) return fallback;
            try {
                return context.getResources().getColor(id, context.getTheme());
            } catch (RuntimeException error) {
                return fallback;
            }
        }

        boolean isDark() {
            return dark;
        }
    }

    private static final class InstalledApp {
        final String name;
        final String packageName;
        final int uid;
        final Drawable icon;
        final boolean system;
        final boolean launchable;

        InstalledApp(String name, String packageName, int uid, Drawable icon,
                boolean system, boolean launchable) {
            this.name = name;
            this.packageName = packageName;
            this.uid = uid;
            this.icon = icon;
            this.system = system;
            this.launchable = launchable;
        }
    }

    private static final class RootStatus {
        final boolean daemonAvailable;
        final boolean enabled;
        final boolean rootVisible;
        final Set<Integer> grantedUids;

        RootStatus(boolean daemonAvailable, boolean enabled, boolean rootVisible,
                Set<Integer> grantedUids) {
            this.daemonAvailable = daemonAvailable;
            this.enabled = enabled;
            this.rootVisible = rootVisible;
            this.grantedUids = grantedUids;
        }

        static RootStatus parse(String output) throws JSONException {
            JSONObject object = new JSONObject(output.trim());
            if (!"meomeorootd".equals(object.optString("daemon"))) {
                throw new JSONException("unexpected daemon");
            }
            JSONArray values = object.optJSONArray("granted_uids");
            if (values == null) throw new JSONException("missing granted_uids");
            Set<Integer> grants = new HashSet<>();
            for (int index = 0; index < values.length(); index++) {
                int uid = values.getInt(index);
                if (uid >= Process.FIRST_APPLICATION_UID) grants.add(uid);
            }
            return new RootStatus(true, object.optBoolean("enabled", false),
                    object.optBoolean("root_visible", false), grants);
        }
    }

    private static final class CommandResult {
        final int exitCode;
        final String output;

        CommandResult(int exitCode, String output) {
            this.exitCode = exitCode;
            this.output = output;
        }
    }
}
