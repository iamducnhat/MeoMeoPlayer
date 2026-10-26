package dev.meomeoplayer.browser;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.app.DownloadManager;
import android.content.ClipData;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.drawable.Drawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.provider.Settings;
import android.text.Editable;
import android.text.TextWatcher;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.Menu;
import android.view.MenuItem;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewParent;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.webkit.CookieManager;
import android.webkit.GeolocationPermissions;
import android.webkit.PermissionRequest;
import android.webkit.SafeBrowsingResponse;
import android.webkit.SslErrorHandler;
import android.webkit.URLUtil;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.net.http.SslError;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.ClientCertRequest;
import android.webkit.HttpAuthHandler;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.HorizontalScrollView;
import android.widget.ImageButton;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.PopupMenu;
import android.widget.ProgressBar;
import android.widget.TextView;
import android.widget.Toast;

import dev.meomeoplayer.ui.MeoMeoContinuousCornerDrawable;
import dev.meomeoplayer.ui.MeoMeoDensity;
import dev.meomeoplayer.ui.MeoMeoDesignTokens;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.UnsupportedEncodingException;
import java.net.URLEncoder;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/**
 * Lightweight native browser for the managed Android guest.
 *
 * The browser intentionally owns its navigation chrome and keeps the web
 * engine as a platform WebView. It does not embed Chromium, depend on Chrome,
 * add a JavaScript bridge, or weaken TLS/Safe Browsing checks.
 */
public final class MainActivity extends Activity {
    private static final int API_MIN = 31;
    private static final int MAX_TABS = 6;
    private static final int REQUEST_FILE = 4101;
    private static final int REQUEST_MEDIA_PERMISSION = 4102;
    private static final int REQUEST_GEO_PERMISSION = 4103;
    private static final String PREFS = "meomeo.browser";
    private static final String PREF_BOOKMARKS = "bookmarks";
    private static final String SEARCH_URL = "https://www.google.com/search?q=";
    private static final String STATE_TAB_COUNT = "meomeo.browser.tab_count";
    private static final String STATE_ACTIVE_TAB = "meomeo.browser.active_tab";
    private static final String STATE_TAB_PREFIX = "meomeo.browser.tab.";
    private static final String STATE_TITLE = "title";
    private static final String STATE_URL = "url";

    private final ArrayList<BrowserTab> tabs = new ArrayList<>();
    private final ArrayList<Bookmark> bookmarks = new ArrayList<>();
    private final HashMap<String, Set<String>> originMediaGrants = new HashMap<>();
    private final HashSet<String> originGeoGrants = new HashSet<>();
    private SharedPreferences preferences;
    private LinearLayout root;
    private LinearLayout toolbar;
    private LinearLayout navigationHost;
    private LinearLayout navigationRow;
    private LinearLayout addressRow;
    private HorizontalScrollView actionsScroller;
    private LinearLayout actionsRow;
    private FrameLayout pageHost;
    private ProgressBar progressBar;
    private ImageButton backButton;
    private ImageButton forwardButton;
    private ImageButton reloadButton;
    private ImageButton newTabButton;
    private ImageButton bookmarkButton;
    private ImageButton shareButton;
    private ImageButton findButton;
    private ImageButton overflowButton;
    private EditText addressField;
    private TextView tabsButton;
    private TextView pageTitle;
    private BrowserTab activeTab;
    private boolean darkTheme;
    private int surfaceColor;
    private int surfaceContainerColor;
    private int surfaceContainerHighColor;
    private int onSurfaceColor;
    private int onSurfaceVariantColor;
    private int accentColor;
    private int outlineColor;
    private MediaPermissionRecord pendingMediaPermission;
    private GeoPermissionRecord pendingGeoPermission;
    // Android delivers runtime results by request code only. Keep the record
    // that owns an in-flight request separately so a newer WebView callback
    // can never consume the older result. New runtime requests are denied
    // until this record has completed.
    private MediaPermissionRecord runtimeMediaPermission;
    private GeoPermissionRecord runtimeGeoPermission;
    private long permissionSequence;
    private ValueCallback<Uri[]> pendingFileCallback;
    private Boolean compactToolbar;
    private Boolean singleRowToolbar;
    private Boolean actionsCollapsed;
    private boolean activityDestroyed;

    private static final class BrowserTab {
        WebView webView;
        String title = "New tab";
        String url = "about:blank";
        boolean loading;
        long navigationEpoch;
        boolean destroyed;
    }

    private static final class MediaPermissionRecord {
        final PermissionGate.Token token;
        final PermissionRequest request;
        final BrowserTab tab;
        final WebView webView;
        final String origin;
        final String[] resources;
        final ArrayList<String> androidPermissions;

        MediaPermissionRecord(PermissionGate.Token token, PermissionRequest request,
                BrowserTab tab, WebView webView, String origin, String[] resources,
                ArrayList<String> androidPermissions) {
            this.token = token;
            this.request = request;
            this.tab = tab;
            this.webView = webView;
            this.origin = origin;
            this.resources = resources.clone();
            this.androidPermissions = new ArrayList<>(androidPermissions);
        }
    }

    private static final class GeoPermissionRecord {
        final PermissionGate.Token token;
        final GeolocationPermissions.Callback callback;
        final BrowserTab tab;
        final WebView webView;
        final String origin;

        GeoPermissionRecord(PermissionGate.Token token, GeolocationPermissions.Callback callback,
                BrowserTab tab, WebView webView, String origin) {
            this.token = token;
            this.callback = callback;
            this.tab = tab;
            this.webView = webView;
            this.origin = origin;
        }
    }

    private static final class Bookmark {
        String title;
        String url;

        Bookmark(String title, String url) {
            this.title = title;
            this.url = url;
        }
    }

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        preferences = getSharedPreferences(PREFS, MODE_PRIVATE);
        readBookmarks();
        updatePalette();
        configureWindow();
        buildChrome();
        WebView.setWebContentsDebuggingEnabled(false);

        int restoredCount = state == null ? 0 : state.getInt(STATE_TAB_COUNT, 0);
        if (restoredCount > 0) {
            restoreTabs(state, Math.min(restoredCount, MAX_TABS));
            int restoredActive = state.getInt(STATE_ACTIVE_TAB, 0);
            switchToTab(Math.max(0, Math.min(restoredActive, tabs.size() - 1)));
        } else {
            addTab("about:blank", true);
        }
        if (state == null) {
            handleIncomingIntent(getIntent());
        }
    }

    private void updatePalette() {
        int mode = getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        darkTheme = mode == Configuration.UI_MODE_NIGHT_YES;
        surfaceColor = MeoMeoDesignTokens.surfaceColor(
                MeoMeoDesignTokens.SurfaceRole.SURFACE, darkTheme, false);
        surfaceContainerColor = MeoMeoDesignTokens.surfaceColor(
                MeoMeoDesignTokens.SurfaceRole.CONTAINER, darkTheme, false);
        surfaceContainerHighColor = MeoMeoDesignTokens.surfaceColor(
                MeoMeoDesignTokens.SurfaceRole.CONTAINER_HIGH, darkTheme, false);
        onSurfaceColor = MeoMeoDesignTokens.onSurfaceColor(darkTheme);
        onSurfaceVariantColor = MeoMeoDesignTokens.onSurfaceVariantColor(darkTheme);
        accentColor = MeoMeoDesignTokens.accentColor(darkTheme);
        // The shared token set intentionally keeps outlines independent from
        // the text color so controls remain legible in both themes.
        outlineColor = darkTheme ? Color.rgb(147, 143, 153) : Color.rgb(121, 116, 126);
    }

    private void configureWindow() {
        Window window = getWindow();
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        window.setStatusBarColor(surfaceColor);
        window.setNavigationBarColor(surfaceColor);
        int flags = View.SYSTEM_UI_FLAG_LAYOUT_STABLE;
        if (!darkTheme && Build.VERSION.SDK_INT >= 23) {
            flags |= View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR;
        }
        if (!darkTheme && Build.VERSION.SDK_INT >= 26) {
            flags |= View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
        }
        window.getDecorView().setSystemUiVisibility(flags);
    }

    private void buildChrome() {
        root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(surfaceColor);
        root.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        root.setOnApplyWindowInsetsListener((view, insets) -> {
            int top = 0;
            int bottom = 0;
            if (Build.VERSION.SDK_INT >= 30) {
                android.graphics.Insets bars = insets.getInsets(
                        WindowInsets.Type.statusBars() | WindowInsets.Type.navigationBars());
                top = bars.top;
                bottom = bars.bottom;
            }
            view.setPadding(0, top, 0, bottom);
            return insets;
        });

        toolbar = new LinearLayout(this);
        toolbar.setOrientation(LinearLayout.VERTICAL);
        toolbar.setPadding(dp(8), dp(8), dp(8), dp(4));
        toolbar.setBackgroundColor(surfaceColor);
        root.addView(toolbar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        navigationHost = new LinearLayout(this);
        navigationHost.setOrientation(LinearLayout.VERTICAL);
        toolbar.addView(navigationHost, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        navigationRow = new LinearLayout(this);
        navigationRow.setGravity(Gravity.CENTER_VERTICAL);
        navigationRow.setBackground(roundRect(surfaceContainerColor, dp(20),
                Color.TRANSPARENT, 0));
        navigationRow.setPadding(dp(2), dp(2), dp(2), dp(2));
        navigationHost.addView(navigationRow, rowParams(0));

        backButton = iconButton(R.drawable.ic_arrow_left, "Back");
        backButton.setOnClickListener(v -> goBack());
        navigationRow.addView(backButton, fixedButtonParams());

        forwardButton = iconButton(R.drawable.ic_arrow_right, "Forward");
        forwardButton.setOnClickListener(v -> goForward());
        navigationRow.addView(forwardButton, fixedButtonParams());

        reloadButton = iconButton(R.drawable.ic_arrow_clockwise, "Reload");
        reloadButton.setOnClickListener(v -> reloadOrStop());
        navigationRow.addView(reloadButton, fixedButtonParams());

        addressRow = new LinearLayout(this);
        addressRow.setGravity(Gravity.CENTER_VERTICAL);
        addressRow.setBackground(roundRect(surfaceContainerColor, dp(20),
                Color.TRANSPARENT, 0));
        addressRow.setPadding(dp(2), dp(2), dp(2), dp(2));
        navigationHost.addView(addressRow, rowParams(dp(4)));

        addressField = new EditText(this);
        addressField.setSingleLine(true);
        addressField.setTextSize(16);
        addressField.setTextColor(onSurfaceColor);
        addressField.setHintTextColor(onSurfaceVariantColor);
        addressField.setHint("Search or enter address");
        addressField.setInputType(android.text.InputType.TYPE_CLASS_TEXT
                | android.text.InputType.TYPE_TEXT_VARIATION_URI);
        addressField.setImeOptions(EditorInfo.IME_ACTION_GO);
        addressField.setMinHeight(dp(48));
        addressField.setPadding(dp(12), 0, dp(8), 0);
        addressField.setSelectAllOnFocus(true);
        addressField.setBackground(roundRect(surfaceContainerHighColor, dp(16),
                Color.TRANSPARENT, 0));
        addressField.setOnEditorActionListener((v, actionId, event) -> {
            boolean enter = event != null && event.getKeyCode() == KeyEvent.KEYCODE_ENTER
                    && event.getAction() == KeyEvent.ACTION_DOWN;
            if (actionId == EditorInfo.IME_ACTION_GO || enter) {
                navigateFromAddress();
                return true;
            }
            return false;
        });
        addressRow.addView(addressField, addressFieldParams());

        tabsButton = textButton("1", "Open tabs");
        tabsButton.setOnClickListener(v -> showTabsDialog());
        addressRow.addView(tabsButton, fixedButtonParams());

        overflowButton = iconButton(R.drawable.ic_dots_three_vertical, "More browser actions");
        overflowButton.setOnClickListener(this::showOverflowMenu);
        addressRow.addView(overflowButton, fixedButtonParams());

        toolbar.addOnLayoutChangeListener((view, left, top, right, bottom,
                oldLeft, oldTop, oldRight, oldBottom) -> updateToolbarLayout());

        actionsScroller = new HorizontalScrollView(this);
        actionsScroller.setHorizontalScrollBarEnabled(false);
        actionsRow = new LinearLayout(this);
        actionsRow.setGravity(Gravity.CENTER_VERTICAL);
        actionsRow.setPadding(0, dp(4), 0, 0);
        actionsScroller.addView(actionsRow, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, Math.max(dp(52), toolbarRowHeight())));
        toolbar.addView(actionsScroller, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, toolbarRowHeight()));

        newTabButton = iconButton(R.drawable.ic_plus, "New tab");
        newTabButton.setOnClickListener(v -> addTab("about:blank", true));
        actionsRow.addView(newTabButton, fixedButtonParams());

        bookmarkButton = iconButton(R.drawable.ic_star, "Bookmark this page");
        bookmarkButton.setOnClickListener(v -> toggleBookmark());
        actionsRow.addView(bookmarkButton, fixedButtonParams());

        shareButton = iconButton(R.drawable.ic_share_network, "Share page");
        shareButton.setOnClickListener(v -> sharePage());
        actionsRow.addView(shareButton, fixedButtonParams());

        findButton = iconButton(R.drawable.ic_magnifying_glass, "Find in page");
        findButton.setOnClickListener(v -> showFindDialog());
        actionsRow.addView(findButton, fixedButtonParams());

        ImageButton bookmarksButton = iconButton(R.drawable.ic_bookmarks_simple, "Bookmarks");
        bookmarksButton.setOnClickListener(v -> showBookmarksDialog());
        actionsRow.addView(bookmarksButton, fixedButtonParams());

        pageTitle = new TextView(this);
        pageTitle.setTextColor(onSurfaceVariantColor);
        pageTitle.setTextSize(12);
        pageTitle.setSingleLine(true);
        pageTitle.setEllipsize(android.text.TextUtils.TruncateAt.END);
        pageTitle.setGravity(Gravity.CENTER_VERTICAL);
        pageTitle.setPadding(dp(8), 0, dp(8), 0);
        actionsRow.addView(pageTitle, new LinearLayout.LayoutParams(dp(180),
                Math.max(dp(48), toolbarRowHeight() - dp(4))));

        progressBar = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        progressBar.setMax(100);
        progressBar.setProgressTintList(android.content.res.ColorStateList.valueOf(accentColor));
        progressBar.setVisibility(View.GONE);
        toolbar.addView(progressBar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(2)));

        pageHost = new FrameLayout(this);
        pageHost.setBackgroundColor(surfaceColor);
        root.addView(pageHost, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
        setContentView(root);
        root.post(this::updateToolbarLayout);
    }

    private LinearLayout.LayoutParams rowParams(int topMargin) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, toolbarRowHeight());
        params.topMargin = topMargin;
        return params;
    }

    private int toolbarRowHeight() {
        // Keep the 48dp target inside a row that can grow with the guest's
        // font scale. At large text sizes a fixed 56dp row clips the address
        // field even though the button target itself is still valid.
        int scaledText = MeoMeoDensity.sp(getResources(), 16);
        return Math.max(dp(56), scaledText + dp(24));
    }

    private LinearLayout.LayoutParams addressFieldParams() {
        return new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f);
    }

    /**
     * Keeps the address field usable on narrow/high-DPI guests.  A 225dp
     * viewport cannot hold five 48dp targets and an address field in one row,
     * so the address actions flow to their own row instead of being clipped.
     */
    private void updateToolbarLayout() {
        if (toolbar == null || toolbar.getWidth() <= 0) return;
        float density = getResources().getDisplayMetrics().density;
        float widthDp = density <= 0f ? 0f : toolbar.getWidth() / density;
        float heightDp = root == null || density <= 0f ? 0f : root.getHeight() / density;
        boolean compact = ToolbarLayoutPolicy.isCompactWidth(widthDp);
        boolean singleRow = ToolbarLayoutPolicy.isSingleAddressRow(heightDp);
        boolean collapseActions = ToolbarLayoutPolicy.shouldCollapseActions(compact, heightDp);
        boolean toolbarChanged = compactToolbar == null
                || compactToolbar.booleanValue() != compact;
        boolean singleRowChanged = singleRowToolbar == null
                || singleRowToolbar.booleanValue() != singleRow;
        boolean actionsChanged = actionsCollapsed == null
                || actionsCollapsed.booleanValue() != collapseActions;
        if (!toolbarChanged && !singleRowChanged && !actionsChanged) return;
        if (toolbarChanged || singleRowChanged) {
            compactToolbar = compact;
            singleRowToolbar = singleRow;
            removeFromParent(addressField);
            removeFromParent(tabsButton);
            removeFromParent(overflowButton);
            if (compact || singleRow) {
                addressRow.addView(addressField, addressFieldParams());
                addressRow.addView(tabsButton, fixedButtonParams());
                addressRow.addView(overflowButton, fixedButtonParams());
                addressRow.setVisibility(View.VISIBLE);
            } else {
                navigationRow.addView(addressField, addressFieldParams());
                navigationRow.addView(tabsButton, fixedButtonParams());
                navigationRow.addView(overflowButton, fixedButtonParams());
                addressRow.setVisibility(View.GONE);
            }
            navigationRow.setVisibility(singleRow ? View.GONE : View.VISIBLE);
        }
        actionsCollapsed = collapseActions;
        if (actionsScroller != null) {
            actionsScroller.setVisibility(collapseActions ? View.GONE : View.VISIBLE);
        }
        navigationHost.requestLayout();
    }

    private void removeFromParent(View view) {
        ViewParent parent = view.getParent();
        if (parent instanceof ViewGroup) {
            ((ViewGroup) parent).removeView(view);
        }
    }

    private LinearLayout.LayoutParams fixedButtonParams() {
        return new LinearLayout.LayoutParams(dp(48), dp(48));
    }

    private ImageButton iconButton(int drawable, String description) {
        ImageButton button = new ImageButton(this);
        button.setImageResource(drawable);
        button.setContentDescription(description);
        button.setColorFilter(onSurfaceColor);
        TypedValue selectable = new TypedValue();
        if (getTheme().resolveAttribute(android.R.attr.selectableItemBackgroundBorderless,
                selectable, true) && selectable.resourceId != 0) {
            button.setBackgroundResource(selectable.resourceId);
        } else {
            button.setBackgroundColor(Color.TRANSPARENT);
        }
        button.setPadding(dp(12), dp(12), dp(12), dp(12));
        button.setMinimumWidth(dp(48));
        button.setMinimumHeight(dp(48));
        button.setFocusable(true);
        return button;
    }

    private TextView textButton(String text, String description) {
        TextView button = new TextView(this);
        button.setText(text);
        button.setTextColor(onSurfaceColor);
        button.setTextSize(14);
        button.setGravity(Gravity.CENTER);
        button.setContentDescription(description);
        button.setBackground(roundRect(surfaceContainerHighColor, dp(14),
                Color.TRANSPARENT, 0));
        button.setFocusable(true);
        return button;
    }

    private Drawable roundRect(int color, int radius, int strokeColor, int strokeWidth) {
        return MeoMeoContinuousCornerDrawable.create(color, radius, strokeColor, strokeWidth);
    }

    private int dp(int value) {
        return MeoMeoDensity.dp(getResources(), value);
    }

    private WebView createWebView(final BrowserTab tab) {
        WebView webView = new WebView(this);
        webView.setBackgroundColor(surfaceColor);
        webView.setFocusable(true);
        webView.setFocusableInTouchMode(true);
        webView.setContentDescription("Web page");
        WebSettings settings = webView.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setDatabaseEnabled(false);
        settings.setMediaPlaybackRequiresUserGesture(true);
        settings.setBuiltInZoomControls(true);
        settings.setDisplayZoomControls(false);
        settings.setSupportZoom(true);
        settings.setSupportMultipleWindows(true);
        settings.setJavaScriptCanOpenWindowsAutomatically(false);
        settings.setAllowFileAccess(false);
        settings.setAllowContentAccess(false);
        settings.setBlockNetworkLoads(false);
        settings.setCacheMode(WebSettings.LOAD_DEFAULT);
        settings.setTextZoom(webTextZoom());
        settings.setOffscreenPreRaster(false);
        if (Build.VERSION.SDK_INT >= 26) {
            settings.setSafeBrowsingEnabled(true);
        }
        if (Build.VERSION.SDK_INT >= 29) {
            settings.setAlgorithmicDarkeningAllowed(false);
        }
        CookieManager cookies = CookieManager.getInstance();
        cookies.setAcceptCookie(true);
        if (Build.VERSION.SDK_INT >= 21) {
            cookies.setAcceptThirdPartyCookies(webView, true);
        }
        webView.setWebViewClient(new BrowserClient(tab));
        webView.setWebChromeClient(new BrowserChrome(tab));
        webView.setDownloadListener((url, userAgent, contentDisposition, mimeType, contentLength) ->
                download(tab, url, userAgent, contentDisposition, mimeType));
        return webView;
    }

    /** Maps Android's user font scale into WebView text zoom without changing
     * the guest's density or layout metrics. */
    private int webTextZoom() {
        float fontScale = getResources().getConfiguration().fontScale;
        if (Float.isNaN(fontScale) || Float.isInfinite(fontScale) || fontScale <= 0f) {
            fontScale = 1f;
        }
        return Math.max(50, Math.min(300, Math.round(fontScale * 100f)));
    }

    /** Invalidates origin prompts before a new document can receive their result. */
    private void beginNavigation(BrowserTab tab) {
        if (tab == null || tab.destroyed) return;
        invalidatePermissionRecordsForTab(tab);
        tab.navigationEpoch++;
    }

    private boolean isTabCurrent(BrowserTab tab, long epoch) {
        return !activityDestroyed
                && tab != null
                && !tab.destroyed
                && tabs.contains(tab)
                && tab.webView != null
                && tab.navigationEpoch == epoch;
    }

    private void invalidatePermissionRecordsForTab(BrowserTab tab) {
        if (tab == null) return;
        MediaPermissionRecord pendingMedia = pendingMediaPermission;
        GeoPermissionRecord pendingGeo = pendingGeoPermission;
        if (pendingMedia != null && pendingMedia.tab == tab) {
            MediaPermissionRecord record = pendingMedia;
            pendingMediaPermission = null;
            try {
                record.request.deny();
            } catch (RuntimeException ignored) {
                // The WebView may already have cancelled the request.
            }
        }
        if (pendingGeo != null && pendingGeo.tab == tab) {
            GeoPermissionRecord record = pendingGeo;
            pendingGeoPermission = null;
            record.callback.invoke(record.origin, false, false);
        }
        if (runtimeMediaPermission != null && runtimeMediaPermission.tab == tab
                && runtimeMediaPermission != pendingMedia) {
            try {
                runtimeMediaPermission.request.deny();
            } catch (RuntimeException ignored) {
                // The WebView may already have cancelled the request.
            }
        }
        if (runtimeGeoPermission != null && runtimeGeoPermission.tab == tab
                && runtimeGeoPermission != pendingGeo) {
            runtimeGeoPermission.callback.invoke(runtimeGeoPermission.origin, false, false);
        }
    }

    private boolean runtimePermissionInFlight() {
        return runtimeMediaPermission != null || runtimeGeoPermission != null;
    }

    private void invalidateAllPermissionRecords() {
        for (BrowserTab tab : tabs) {
            invalidatePermissionRecordsForTab(tab);
        }
    }

    private boolean isMediaRecordCurrent(MediaPermissionRecord record) {
        return !activityDestroyed
                && record != null
                && pendingMediaPermission == record
                && tabs.contains(record.tab)
                && !record.tab.destroyed
                && record.tab.webView == record.webView
                && PermissionGate.matches(record.token, record.tab, record.webView,
                        record.tab.navigationEpoch, record.origin, record.resources);
    }

    private boolean isGeoRecordCurrent(GeoPermissionRecord record) {
        return !activityDestroyed
                && record != null
                && pendingGeoPermission == record
                && tabs.contains(record.tab)
                && !record.tab.destroyed
                && record.tab.webView == record.webView
                && PermissionGate.matches(record.token, record.tab, record.webView,
                        record.tab.navigationEpoch, record.origin, new String[0]);
    }

    private void addTab(String url, boolean activate) {
        if (tabs.size() >= MAX_TABS) {
            toast("Close a tab before opening another");
            return;
        }
        BrowserTab tab = new BrowserTab();
        tab.webView = createWebView(tab);
        tabs.add(tab);
        pageHost.addView(tab.webView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        tab.webView.setVisibility(View.GONE);
        if (activate) {
            switchToTab(tabs.size() - 1);
        }
        if (url != null && !url.isEmpty()) {
            tab.url = url;
            tab.webView.loadUrl(url);
        }
        updateChrome();
    }

    private void restoreTabs(Bundle state, int count) {
        for (int i = 0; i < count; i++) {
            Bundle tabState = state.getBundle(STATE_TAB_PREFIX + i);
            BrowserTab tab = new BrowserTab();
            tab.webView = createWebView(tab);
            tabs.add(tab);
            pageHost.addView(tab.webView, new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
            tab.webView.setVisibility(View.GONE);
            tab.webView.onPause();
            boolean restored = tabState != null && tab.webView.restoreState(tabState) != null;
            if (!restored) {
                tab.url = tabState == null ? "about:blank"
                        : tabState.getString(STATE_URL, "about:blank");
                tab.title = tabState == null ? "New tab"
                        : tabState.getString(STATE_TITLE, "New tab");
                tab.webView.loadUrl(tab.url);
            } else if (tabState != null) {
                tab.title = tabState.getString(STATE_TITLE, "New tab");
                tab.url = tabState.getString(STATE_URL, "about:blank");
            }
        }
        if (tabs.isEmpty()) {
            addTab("about:blank", true);
        }
    }

    private void switchToTab(int index) {
        if (index < 0 || index >= tabs.size()) {
            return;
        }
        if (activeTab != null) {
            invalidatePermissionRecordsForTab(activeTab);
            activeTab.webView.onPause();
            activeTab.webView.setVisibility(View.GONE);
        }
        activeTab = tabs.get(index);
        activeTab.webView.onResume();
        activeTab.webView.setVisibility(View.VISIBLE);
        activeTab.webView.requestFocus();
        updateChrome();
    }

    private int activeIndex() {
        return activeTab == null ? 0 : tabs.indexOf(activeTab);
    }

    private void closeActiveTab() {
        if (activeTab == null) {
            return;
        }
        if (tabs.size() == 1) {
            beginNavigation(activeTab);
            activeTab.webView.loadUrl("about:blank");
            activeTab.title = "New tab";
            activeTab.url = "about:blank";
            updateChrome();
            return;
        }
        int oldIndex = activeIndex();
        invalidatePermissionRecordsForTab(activeTab);
        activeTab.destroyed = true;
        pageHost.removeView(activeTab.webView);
        activeTab.webView.stopLoading();
        activeTab.webView.onPause();
        activeTab.webView.destroy();
        tabs.remove(oldIndex);
        int next = Math.min(oldIndex, tabs.size() - 1);
        activeTab = null;
        switchToTab(next);
    }

    private void goBack() {
        if (activeTab != null && activeTab.webView.canGoBack()) {
            beginNavigation(activeTab);
            activeTab.webView.goBack();
        }
    }

    private void goForward() {
        if (activeTab != null && activeTab.webView.canGoForward()) {
            beginNavigation(activeTab);
            activeTab.webView.goForward();
        }
    }

    private void reloadOrStop() {
        if (activeTab == null) {
            return;
        }
        if (activeTab.loading) {
            beginNavigation(activeTab);
            activeTab.webView.stopLoading();
            activeTab.loading = false;
        } else {
            beginNavigation(activeTab);
            activeTab.webView.reload();
        }
        updateChrome();
    }

    private void navigateFromAddress() {
        if (activeTab == null) {
            return;
        }
        String raw = addressField.getText().toString().trim();
        if (raw.isEmpty()) {
            return;
        }
        String destination = normalizeAddress(raw);
        if (destination == null) {
            toast("Only web addresses and HTTPS search are supported");
            return;
        }
        addressField.clearFocus();
        ((InputMethodManager) getSystemService(INPUT_METHOD_SERVICE))
                .hideSoftInputFromWindow(addressField.getWindowToken(), 0);
        beginNavigation(activeTab);
        activeTab.webView.loadUrl(destination);
    }

    private String normalizeAddress(String raw) {
        String lower = raw.toLowerCase(Locale.ROOT);
        if (lower.startsWith("javascript:") || lower.startsWith("file:")
                || lower.startsWith("content:") || lower.startsWith("data:")) {
            return null;
        }
        if (lower.startsWith("https://") || lower.startsWith("http://")) {
            return raw;
        }
        if (raw.contains(" ") || !raw.contains(".")) {
            try {
                return SEARCH_URL + URLEncoder.encode(raw, "UTF-8");
            } catch (UnsupportedEncodingException e) {
                return null;
            }
        }
        return "https://" + raw;
    }

    private boolean isWebUrl(Uri uri) {
        if (uri == null || uri.getScheme() == null) {
            return false;
        }
        String scheme = uri.getScheme().toLowerCase(Locale.ROOT);
        return "https".equals(scheme) || "http".equals(scheme);
    }

    private boolean isSecureOrigin(Uri uri) {
        if (uri == null || uri.getScheme() == null) {
            return false;
        }
        String scheme = uri.getScheme().toLowerCase(Locale.ROOT);
        if ("https".equals(scheme)) {
            return true;
        }
        return "http".equals(scheme)
                && ("localhost".equalsIgnoreCase(uri.getHost())
                || "127.0.0.1".equals(uri.getHost()));
    }

    private void openExternal(Uri uri) {
        if (!isAllowedExternalScheme(uri)) {
            toast("This link cannot be opened safely");
            return;
        }
        try {
            Intent intent = new Intent(Intent.ACTION_VIEW, uri);
            startActivity(Intent.createChooser(intent, "Open link with"));
        } catch (Exception e) {
            toast("No app can open this link");
        }
    }

    private boolean isAllowedExternalScheme(Uri uri) {
        if (uri == null || uri.getScheme() == null) return false;
        String scheme = uri.getScheme().toLowerCase(Locale.ROOT);
        return "mailto".equals(scheme)
                || "tel".equals(scheme)
                || "geo".equals(scheme)
                || "market".equals(scheme);
    }

    private void updateChrome() {
        if (activeTab == null) {
            return;
        }
        WebView webView = activeTab.webView;
        backButton.setEnabled(webView.canGoBack());
        forwardButton.setEnabled(webView.canGoForward());
        backButton.setAlpha(webView.canGoBack() ? 1f : 0.45f);
        forwardButton.setAlpha(webView.canGoForward() ? 1f : 0.45f);
        reloadButton.setImageResource(activeTab.loading ? R.drawable.ic_x
                : R.drawable.ic_arrow_clockwise);
        reloadButton.setContentDescription(activeTab.loading ? "Stop loading" : "Reload");
        String currentUrl = webView.getUrl();
        if (!addressField.hasFocus()) {
            addressField.setText(currentUrl == null || "about:blank".equals(currentUrl)
                    ? "" : currentUrl);
        }
        pageTitle.setText(activeTab.title == null ? "New tab" : activeTab.title);
        tabsButton.setText(String.valueOf(tabs.size()));
        tabsButton.setContentDescription(tabs.size() + " open tabs");
        bookmarkButton.setAlpha(isBookmarked(currentUrl) ? 1f : 0.72f);
        progressBar.setVisibility(activeTab.loading ? View.VISIBLE : View.GONE);
    }

    private void showOverflowMenu(View anchor) {
        PopupMenu menu = new PopupMenu(this, anchor);
        Menu items = menu.getMenu();
        if (Boolean.TRUE.equals(singleRowToolbar)) {
            MenuItem backItem = items.add("Back").setOnMenuItemClickListener(item -> {
                goBack();
                return true;
            });
            backItem.setEnabled(activeTab != null && activeTab.webView.canGoBack());
            MenuItem forwardItem = items.add("Forward").setOnMenuItemClickListener(item -> {
                goForward();
                return true;
            });
            forwardItem.setEnabled(activeTab != null && activeTab.webView.canGoForward());
            MenuItem reloadItem = items.add(activeTab != null && activeTab.loading
                    ? "Stop loading" : "Reload").setOnMenuItemClickListener(item -> {
                reloadOrStop();
                return true;
            });
            reloadItem.setEnabled(activeTab != null);
        }
        items.add("New tab").setOnMenuItemClickListener(item -> {
            addTab("about:blank", true);
            return true;
        });
        items.add("Close tab").setOnMenuItemClickListener(item -> {
            closeActiveTab();
            return true;
        });
        items.add("Bookmark this page").setOnMenuItemClickListener(item -> {
            toggleBookmark();
            return true;
        });
        items.add("Bookmarks").setOnMenuItemClickListener(item -> {
            showBookmarksDialog();
            return true;
        });
        items.add("Find in page").setOnMenuItemClickListener(item -> {
            showFindDialog();
            return true;
        });
        items.add("Share page").setOnMenuItemClickListener(item -> {
            sharePage();
            return true;
        });
        items.add("WebView provider").setOnMenuItemClickListener(item -> {
            showProviderDialog();
            return true;
        });
        menu.show();
    }

    private void showTabsDialog() {
        if (tabs.isEmpty()) {
            return;
        }
        String[] labels = new String[tabs.size()];
        for (int i = 0; i < tabs.size(); i++) {
            BrowserTab tab = tabs.get(i);
            String title = tab.title == null || tab.title.isEmpty() ? "New tab" : tab.title;
            labels[i] = title + "\n" + (tab.url == null ? "about:blank" : tab.url);
        }
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("Tabs")
                .setSingleChoiceItems(labels, activeIndex(), (d, which) -> {
                    switchToTab(which);
                    d.dismiss();
                })
                .setNegativeButton("Close current", (d, which) -> closeActiveTab())
                .setPositiveButton("New tab", (d, which) -> addTab("about:blank", true))
                .create();
        dialog.show();
    }

    private void toggleBookmark() {
        if (activeTab == null || activeTab.webView.getUrl() == null
                || !isWebUrl(Uri.parse(activeTab.webView.getUrl()))) {
            toast("Open a web page before bookmarking it");
            return;
        }
        String url = activeTab.webView.getUrl();
        for (int i = 0; i < bookmarks.size(); i++) {
            if (url.equals(bookmarks.get(i).url)) {
                bookmarks.remove(i);
                saveBookmarks();
                updateChrome();
                toast("Bookmark removed");
                return;
            }
        }
        bookmarks.add(0, new Bookmark(activeTab.title, url));
        while (bookmarks.size() > 50) {
            bookmarks.remove(bookmarks.size() - 1);
        }
        saveBookmarks();
        updateChrome();
        toast("Bookmark saved");
    }

    private boolean isBookmarked(String url) {
        if (url == null) {
            return false;
        }
        for (Bookmark bookmark : bookmarks) {
            if (url.equals(bookmark.url)) {
                return true;
            }
        }
        return false;
    }

    private void showBookmarksDialog() {
        if (bookmarks.isEmpty()) {
            new AlertDialog.Builder(this)
                    .setTitle("Bookmarks")
                    .setMessage("Pages you save will appear here.")
                    .setPositiveButton("Done", null)
                    .show();
            return;
        }
        String[] labels = new String[bookmarks.size()];
        for (int i = 0; i < bookmarks.size(); i++) {
            Bookmark b = bookmarks.get(i);
            labels[i] = (b.title == null || b.title.isEmpty() ? "Saved page" : b.title)
                    + "\n" + b.url;
        }
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("Bookmarks")
                .setItems(labels, (d, which) -> {
                    if (activeTab != null) {
                        beginNavigation(activeTab);
                        activeTab.webView.loadUrl(bookmarks.get(which).url);
                    }
                })
                .setNeutralButton("Clear all", (d, which) -> {
                    bookmarks.clear();
                    saveBookmarks();
                    updateChrome();
                })
                .setNegativeButton("Done", null)
                .create();
        dialog.show();
    }

    private void showFindDialog() {
        if (activeTab == null) {
            return;
        }
        final EditText query = new EditText(this);
        query.setSingleLine(true);
        query.setHint("Find on this page");
        query.setTextSize(16);
        query.setPadding(dp(12), dp(8), dp(12), dp(8));
        query.setSelectAllOnFocus(true);
        query.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) { }
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {
                if (activeTab != null) {
                    activeTab.webView.findAllAsync(s.toString());
                }
            }
            @Override public void afterTextChanged(Editable s) { }
        });
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("Find in page")
                .setView(query)
                .setNeutralButton("Previous", null)
                .setNegativeButton("Done", (d, which) -> {
                    if (activeTab != null) activeTab.webView.clearMatches();
                })
                .setPositiveButton("Next", null)
                .create();
        dialog.setOnShowListener(d -> {
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
                if (activeTab != null) activeTab.webView.findNext(true);
            });
            dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(v -> {
                if (activeTab != null) activeTab.webView.findNext(false);
            });
            query.requestFocus();
            dialog.getWindow().setSoftInputMode(
                    android.view.WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_VISIBLE);
        });
        dialog.show();
    }

    private void sharePage() {
        if (activeTab == null || activeTab.webView.getUrl() == null) {
            toast("There is no page to share");
            return;
        }
        Intent intent = new Intent(Intent.ACTION_SEND);
        intent.setType("text/plain");
        intent.putExtra(Intent.EXTRA_TEXT, activeTab.webView.getUrl());
        intent.putExtra(Intent.EXTRA_TITLE, activeTab.title);
        startActivity(Intent.createChooser(intent, "Share page"));
    }

    private void showProviderDialog() {
        PackageInfo packageInfo = null;
        if (Build.VERSION.SDK_INT >= 26) {
            packageInfo = WebView.getCurrentWebViewPackage();
        }
        String provider;
        if (packageInfo == null) {
            provider = "No WebView provider is available for this guest.";
        } else {
            provider = packageInfo.packageName + "\nVersion " + packageInfo.versionName
                    + " (" + packageInfo.versionCode + ")";
        }
        new AlertDialog.Builder(this)
                .setTitle("WebView provider")
                .setMessage(provider + "\n\nSafe Browsing stays enabled. TLS certificate errors are rejected, and cleartext traffic is disabled by the app policy.")
                .setPositiveButton("Done", null)
                .show();
    }

    private void download(BrowserTab tab, String url, String userAgent,
            String contentDisposition, String mimeType) {
        if (url == null || !isWebUrl(Uri.parse(url))) {
            toast("This download URL is not a web address");
            return;
        }
        try {
            String filename = URLUtil.guessFileName(url, contentDisposition, mimeType)
                    .replace('/', '_').replace('\\', '_');
            DownloadManager.Request request = new DownloadManager.Request(Uri.parse(url));
            request.setTitle(filename);
            request.setDescription("Downloading from MeoMeo Browser");
            request.setMimeType(mimeType == null ? "application/octet-stream" : mimeType);
            request.setNotificationVisibility(
                    DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED);
            if (userAgent != null) request.addRequestHeader("User-Agent", userAgent);
            String cookie = CookieManager.getInstance().getCookie(url);
            if (cookie != null) request.addRequestHeader("Cookie", cookie);
            request.setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, filename);
            DownloadManager manager = (DownloadManager) getSystemService(DOWNLOAD_SERVICE);
            if (manager == null) {
                toast("Downloads are unavailable in this guest");
                return;
            }
            manager.enqueue(request);
            toast("Download started");
        } catch (Exception e) {
            toast("Could not start download");
        }
    }

    private void readBookmarks() {
        bookmarks.clear();
        String raw = preferences.getString(PREF_BOOKMARKS, "[]");
        try {
            JSONArray array = new JSONArray(raw);
            for (int i = 0; i < array.length() && bookmarks.size() < 50; i++) {
                JSONObject object = array.optJSONObject(i);
                if (object == null) continue;
                String url = object.optString("url", "");
                if (isWebUrl(Uri.parse(url))) {
                    bookmarks.add(new Bookmark(object.optString("title", "Saved page"), url));
                }
            }
        } catch (JSONException ignored) {
            preferences.edit().remove(PREF_BOOKMARKS).apply();
        }
    }

    private void saveBookmarks() {
        JSONArray array = new JSONArray();
        for (Bookmark bookmark : bookmarks) {
            JSONObject object = new JSONObject();
            try {
                object.put("title", bookmark.title == null ? "Saved page" : bookmark.title);
                object.put("url", bookmark.url);
                array.put(object);
            } catch (JSONException ignored) {
                // The values are strings and should always be serializable.
            }
        }
        preferences.edit().putString(PREF_BOOKMARKS, array.toString()).apply();
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        outState.putInt(STATE_TAB_COUNT, tabs.size());
        outState.putInt(STATE_ACTIVE_TAB, activeIndex());
        for (int i = 0; i < tabs.size(); i++) {
            BrowserTab tab = tabs.get(i);
            Bundle tabState = new Bundle();
            tabState.putString(STATE_TITLE, tab.title);
            tabState.putString(STATE_URL, tab.webView.getUrl());
            tab.webView.saveState(tabState);
            outState.putBundle(STATE_TAB_PREFIX + i, tabState);
        }
        super.onSaveInstanceState(outState);
    }

    @Override
    public void onBackPressed() {
        if (activeTab != null && activeTab.webView.canGoBack()) {
            activeTab.webView.goBack();
        } else {
            super.onBackPressed();
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleIncomingIntent(intent);
    }

    /** Opens an external ACTION_VIEW web URL in the current tab. */
    private void handleIncomingIntent(Intent intent) {
        if (intent == null || !Intent.ACTION_VIEW.equals(intent.getAction())) return;
        Uri uri = intent.getData();
        if (!isWebUrl(uri)) {
            toast("Only HTTP and HTTPS links can open in MeoMeo Browser");
            return;
        }
        if (activeTab == null) {
            addTab(uri.toString(), true);
        } else {
            beginNavigation(activeTab);
            activeTab.webView.loadUrl(uri.toString());
        }
    }

    @Override
    protected void onPause() {
        for (BrowserTab tab : tabs) {
            tab.webView.onPause();
        }
        super.onPause();
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (activeTab != null) {
            activeTab.webView.onResume();
        }
    }

    @Override
    protected void onDestroy() {
        activityDestroyed = true;
        invalidateAllPermissionRecords();
        if (pendingFileCallback != null) {
            pendingFileCallback.onReceiveValue(null);
            pendingFileCallback = null;
        }
        for (BrowserTab tab : tabs) {
            tab.destroyed = true;
        }
        super.onDestroy();
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != REQUEST_FILE || pendingFileCallback == null) {
            return;
        }
        Uri[] results = null;
        if (resultCode == RESULT_OK && data != null) {
            if (data.getClipData() != null) {
                ClipData clip = data.getClipData();
                results = new Uri[clip.getItemCount()];
                for (int i = 0; i < clip.getItemCount(); i++) {
                    results[i] = clip.getItemAt(i).getUri();
                }
            } else if (data.getData() != null) {
                results = new Uri[] { data.getData() };
            }
        }
        pendingFileCallback.onReceiveValue(results);
        pendingFileCallback = null;
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        if (requestCode == REQUEST_MEDIA_PERMISSION && runtimeMediaPermission != null) {
            MediaPermissionRecord record = runtimeMediaPermission;
            runtimeMediaPermission = null;
            if (!isMediaRecordCurrent(record)) {
                if (pendingMediaPermission == record) pendingMediaPermission = null;
                try {
                    record.request.deny();
                } catch (RuntimeException ignored) {
                    // WebView may have cancelled the request while Android's
                    // runtime dialog was still visible.
                }
                return;
            }
            boolean granted = results != null && results.length > 0;
            if (results != null) {
                for (int result : results) granted &= result == PackageManager.PERMISSION_GRANTED;
            }
            pendingMediaPermission = null;
            if (granted) {
                rememberMediaGrant(record.origin, record.resources);
                record.request.grant(record.resources);
            } else {
                record.request.deny();
            }
        } else if (requestCode == REQUEST_GEO_PERMISSION && runtimeGeoPermission != null) {
            GeoPermissionRecord record = runtimeGeoPermission;
            runtimeGeoPermission = null;
            if (!isGeoRecordCurrent(record)) {
                if (pendingGeoPermission == record) pendingGeoPermission = null;
                record.callback.invoke(record.origin, false, false);
                return;
            }
            boolean granted = false;
            if (results != null) {
                for (int result : results) granted |= result == PackageManager.PERMISSION_GRANTED;
            }
            pendingGeoPermission = null;
            if (granted) originGeoGrants.add(record.origin);
            record.callback.invoke(record.origin, granted, false);
        }
    }

    private void handleRendererGone(BrowserTab tab) {
        int index = tabs.indexOf(tab);
        if (index < 0) return;
        invalidatePermissionRecordsForTab(tab);
        tab.destroyed = true;
        pageHost.removeView(tab.webView);
        tab.webView.destroy();
        tabs.remove(index);
        if (tabs.isEmpty()) {
            activeTab = null;
            addTab("about:blank", true);
        } else {
            activeTab = null;
            switchToTab(Math.min(index, tabs.size() - 1));
        }
        toast("The page renderer restarted; the tab was reset");
    }

    private void toast(String message) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
    }

    private final class BrowserClient extends WebViewClient {
        private final BrowserTab tab;

        BrowserClient(BrowserTab tab) {
            this.tab = tab;
        }

        @Override
        public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
            if (request == null) return true;
            Uri uri = request.getUrl();
            if (isWebUrl(uri)) return false;
            // Only an explicit main-frame gesture may launch another app.
            // Subframes and redirects fail closed.
            if (request.isForMainFrame() && request.hasGesture()
                    && isAllowedExternalScheme(uri)) {
                openExternal(uri);
            }
            return true;
        }

        @Override
        public boolean shouldOverrideUrlLoading(WebView view, String url) {
            Uri uri = url == null ? null : Uri.parse(url);
            if (isWebUrl(uri)) return false;
            // The legacy overload has no frame or gesture metadata, so it
            // cannot safely authorize a custom-scheme launch.
            return true;
        }

        @Override
        public void onPageStarted(WebView view, String url, android.graphics.Bitmap favicon) {
            beginNavigation(tab);
            tab.url = url == null ? "about:blank" : url;
            tab.loading = true;
            updateChrome();
        }

        @Override
        public void onPageFinished(WebView view, String url) {
            tab.url = url == null ? tab.url : url;
            tab.loading = false;
            updateChrome();
        }

        @Override
        public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
            if (request != null && request.isForMainFrame()) {
                tab.loading = false;
                updateChrome();
                toast("Page could not be loaded");
            }
        }

        @Override
        public void onReceivedSslError(WebView view, SslErrorHandler handler, SslError error) {
            handler.cancel();
            tab.loading = false;
            updateChrome();
            toast("Secure connection could not be verified");
        }

        @Override
        public void onSafeBrowsingHit(WebView view, WebResourceRequest request,
                int threatType, SafeBrowsingResponse response) {
            response.backToSafety(true);
            toast("Safe Browsing blocked this page");
        }

        @Override
        public void onReceivedClientCertRequest(WebView view, ClientCertRequest request) {
            request.cancel();
        }

        @Override
        public void onReceivedHttpAuthRequest(WebView view, HttpAuthHandler handler,
                String host, String realm) {
            handler.cancel();
        }

        @Override
        public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
            handleRendererGone(tab);
            return true;
        }
    }

    private final class BrowserChrome extends WebChromeClient {
        private final BrowserTab tab;

        BrowserChrome(BrowserTab tab) {
            this.tab = tab;
        }

        @Override
        public void onReceivedTitle(WebView view, String title) {
            tab.title = title == null || title.isEmpty() ? "New tab" : title;
            updateChrome();
        }

        @Override
        public void onProgressChanged(WebView view, int progress) {
            tab.loading = progress < 100;
            progressBar.setProgress(progress);
            updateChrome();
        }

        @Override
        public void onPermissionRequest(PermissionRequest request) {
            long epoch = tab.navigationEpoch;
            runOnUiThread(() -> handlePermissionRequest(tab, epoch, request));
        }

        @Override
        public void onPermissionRequestCanceled(PermissionRequest request) {
            if (pendingMediaPermission != null
                    && pendingMediaPermission.request == request) {
                cancelMediaPermission(request);
            }
        }

        @Override
        public void onGeolocationPermissionsShowPrompt(String origin,
                GeolocationPermissions.Callback callback) {
            long epoch = tab.navigationEpoch;
            runOnUiThread(() -> handleGeolocationRequest(tab, epoch, origin, callback));
        }

        @Override
        public boolean onShowFileChooser(WebView webView, ValueCallback<Uri[]> callback,
                FileChooserParams params) {
            if (pendingFileCallback != null) pendingFileCallback.onReceiveValue(null);
            pendingFileCallback = callback;
            try {
                Intent intent = params.createIntent();
                intent.addCategory(Intent.CATEGORY_OPENABLE);
                startActivityForResult(intent, REQUEST_FILE);
                return true;
            } catch (Exception e) {
                pendingFileCallback = null;
                callback.onReceiveValue(null);
                toast("File picker is unavailable");
                return true;
            }
        }
    }

    private void handlePermissionRequest(BrowserTab tab, long epoch,
            PermissionRequest request) {
        if (!isTabCurrent(tab, epoch) || request == null
                || !isSecureOrigin(request.getOrigin())) {
            if (request != null) request.deny();
            return;
        }
        if (runtimePermissionInFlight()) {
            // There is no token in Android's runtime callback. Serialise the
            // OS dialog instead of allowing its result to reach this request.
            request.deny();
            return;
        }
        String origin = request.getOrigin().toString();
        String[] requested = request.getResources();
        if (requested == null) {
            request.deny();
            return;
        }
        ArrayList<String> androidPermissions = new ArrayList<>();
        ArrayList<String> acceptedResources = new ArrayList<>();
        for (String resource : requested) {
            if (PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(resource)) {
                if (!acceptedResources.contains(resource)) {
                    androidPermissions.add(Manifest.permission.CAMERA);
                    acceptedResources.add(resource);
                }
            } else if (PermissionRequest.RESOURCE_AUDIO_CAPTURE.equals(resource)) {
                if (!acceptedResources.contains(resource)) {
                    androidPermissions.add(Manifest.permission.RECORD_AUDIO);
                    acceptedResources.add(resource);
                }
            } else {
                request.deny();
                return;
            }
        }
        if (acceptedResources.isEmpty()) {
            request.deny();
            return;
        }
        if (pendingMediaPermission != null) {
            invalidatePermissionRecordsForTab(pendingMediaPermission.tab);
        }
        String[] resources = acceptedResources.toArray(new String[0]);
        PermissionGate.Token token = new PermissionGate.Token(++permissionSequence,
                tab, tab.webView, epoch, origin, resources);
        MediaPermissionRecord record = new MediaPermissionRecord(token, request, tab,
                tab.webView, origin, resources, androidPermissions);
        pendingMediaPermission = record;
        if (!hasMediaGrant(origin, resources)) {
            showMediaConsentDialog(record);
            return;
        }
        continueMediaPermission(record);
    }

    private void showMediaConsentDialog(MediaPermissionRecord record) {
        new AlertDialog.Builder(this)
                .setTitle("Allow site access?")
                .setMessage(record.origin + "\n\nThis site is asking to use "
                        + mediaPermissionLabel(record.resources) + ".")
                .setNegativeButton("Deny", (dialog, which) -> denyMediaPermission(record))
                .setPositiveButton("Allow", (dialog, which) -> continueMediaPermission(record))
                .setOnCancelListener(dialog -> denyMediaPermission(record))
                .show();
    }

    private String mediaPermissionLabel(String[] resources) {
        boolean video = false;
        boolean audio = false;
        for (String resource : resources) {
            video |= PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(resource);
            audio |= PermissionRequest.RESOURCE_AUDIO_CAPTURE.equals(resource);
        }
        if (video && audio) return "the camera and microphone";
        if (video) return "the camera";
        return "the microphone";
    }

    private void continueMediaPermission(MediaPermissionRecord record) {
        if (!isMediaRecordCurrent(record)) return;
        ArrayList<String> missing = new ArrayList<>();
        for (String permission : record.androidPermissions) {
            if (checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED
                    && !missing.contains(permission)) {
                missing.add(permission);
            }
        }
        if (missing.isEmpty()) {
            rememberMediaGrant(record.origin, record.resources);
            record.request.grant(record.resources);
            clearPendingMediaPermission(record);
        } else {
            runtimeMediaPermission = record;
            requestPermissions(missing.toArray(new String[0]), REQUEST_MEDIA_PERMISSION);
        }
    }

    private boolean hasMediaGrant(String origin, String[] resources) {
        Set<String> grants = originMediaGrants.get(origin);
        if (grants == null) return false;
        for (String resource : resources) {
            if (!grants.contains(resource)) return false;
        }
        return true;
    }

    private void rememberMediaGrant(String origin, String[] resources) {
        if (origin == null) return;
        Set<String> grants = originMediaGrants.get(origin);
        if (grants == null) {
            grants = new HashSet<>();
            originMediaGrants.put(origin, grants);
        }
        Collections.addAll(grants, resources);
    }

    private void denyMediaPermission(MediaPermissionRecord record) {
        if (pendingMediaPermission != record) return;
        pendingMediaPermission = null;
        try {
            record.request.deny();
        } catch (RuntimeException ignored) {
            // The WebView may have cancelled the request while the dialog was open.
        }
    }

    private void cancelMediaPermission(PermissionRequest request) {
        if (pendingMediaPermission == null
                || pendingMediaPermission.request != request) return;
        MediaPermissionRecord record = pendingMediaPermission;
        pendingMediaPermission = null;
        try {
            record.request.deny();
        } catch (RuntimeException ignored) {
            // WebView can deliver cancellation after it has already denied.
        }
    }

    private void clearPendingMediaPermission(MediaPermissionRecord record) {
        if (pendingMediaPermission == record) pendingMediaPermission = null;
    }

    private void handleGeolocationRequest(BrowserTab tab, long epoch, String origin,
            GeolocationPermissions.Callback callback) {
        if (!isTabCurrent(tab, epoch) || origin == null || callback == null
                || !isSecureOrigin(Uri.parse(origin))) {
            if (callback != null) callback.invoke(origin, false, false);
            return;
        }
        if (runtimePermissionInFlight()) {
            // Android has one result channel per request code; keep requests
            // serialized so an older location result cannot grant this one.
            callback.invoke(origin, false, false);
            return;
        }
        if (pendingGeoPermission != null) {
            invalidatePermissionRecordsForTab(pendingGeoPermission.tab);
        }
        PermissionGate.Token token = new PermissionGate.Token(++permissionSequence,
                tab, tab.webView, epoch, origin, new String[0]);
        GeoPermissionRecord record = new GeoPermissionRecord(token, callback, tab,
                tab.webView, origin);
        pendingGeoPermission = record;
        showOrContinueGeolocationRequest(record);
    }

    private void showOrContinueGeolocationRequest(GeoPermissionRecord record) {
        if (!isGeoRecordCurrent(record)) return;
        boolean coarse = checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION)
                == PackageManager.PERMISSION_GRANTED;
        boolean fine = checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION)
                == PackageManager.PERMISSION_GRANTED;
        if (originGeoGrants.contains(record.origin) && (coarse || fine)) {
            pendingGeoPermission = null;
            record.callback.invoke(record.origin, true, false);
        } else if (!originGeoGrants.contains(record.origin)) {
            new AlertDialog.Builder(this)
                    .setTitle("Allow location access?")
                    .setMessage(record.origin + "\n\nThis site is asking for your location.")
                    .setNegativeButton("Deny", (dialog, which) -> denyGeolocation(record))
                    .setPositiveButton("Allow", (dialog, which) ->
                            requestGeolocationRuntimePermission(record))
                    .setOnCancelListener(dialog -> denyGeolocation(record))
                    .show();
        } else {
            requestGeolocationRuntimePermission(record);
        }
    }

    private void requestGeolocationRuntimePermission(GeoPermissionRecord record) {
        if (!isGeoRecordCurrent(record)) return;
        boolean coarse = checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION)
                == PackageManager.PERMISSION_GRANTED;
        boolean fine = checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION)
                == PackageManager.PERMISSION_GRANTED;
        if (coarse || fine) {
            pendingGeoPermission = null;
            originGeoGrants.add(record.origin);
            record.callback.invoke(record.origin, true, false);
        } else {
            runtimeGeoPermission = record;
            requestPermissions(new String[] {
                    Manifest.permission.ACCESS_COARSE_LOCATION,
                    Manifest.permission.ACCESS_FINE_LOCATION
            }, REQUEST_GEO_PERMISSION);
        }
    }

    private void denyGeolocation(GeoPermissionRecord record) {
        if (pendingGeoPermission != record) return;
        pendingGeoPermission = null;
        record.callback.invoke(record.origin, false, false);
    }
}
