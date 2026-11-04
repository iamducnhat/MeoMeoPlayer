package dev.meomeoplayer.home;

import dev.meomeoplayer.ui.MeoMeoContinuousCornerDrawable;
import dev.meomeoplayer.ui.MeoMeoCornerPath;
import dev.meomeoplayer.ui.MeoMeoDesignTokens;
import dev.meomeoplayer.ui.MeoMeoDensity;
import dev.meomeoplayer.ui.MeoMeoMotion;

import android.app.Activity;
import android.app.AlertDialog;
import android.app.ActivityOptions;
import android.app.WallpaperManager;
import android.content.ActivityNotFoundException;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.res.ColorStateList;
import android.content.pm.ActivityInfo;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.database.ContentObserver;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ColorFilter;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.PixelFormat;
import android.graphics.RecordingCanvas;
import android.graphics.Rect;
import android.graphics.RectF;
import android.graphics.RenderEffect;
import android.graphics.RenderNode;
import android.graphics.Shader;
import android.graphics.drawable.AdaptiveIconDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.graphics.drawable.StateListDrawable;
import android.os.Build;
import android.os.Bundle;
import android.os.PowerManager;
import android.net.Uri;
import android.content.res.Configuration;
import android.provider.Settings;
import android.text.Editable;
import android.text.InputType;
import android.text.Layout;
import android.text.TextWatcher;
import android.view.GestureDetector;
import android.view.Gravity;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.Menu;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.view.accessibility.AccessibilityManager;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.view.animation.Interpolator;
import android.view.animation.PathInterpolator;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;
import android.widget.BaseAdapter;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.GridView;
import android.widget.ImageButton;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.PopupMenu;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Executor;
import java.util.function.Consumer;

/**
 * A wallpaper-first native HOME activity for a MeoMeoPlayer guest.
 *
 * The guest HOME is intentionally composed like a launcher: real application
 * icons, labels below them, and a full-width adaptive grid. The host toolbar
 * owns physical Back/Home/Recent controls, so this surface does not add an
 * Android navigation bar or system taskbar; its small favorites dock belongs
 * only to this HOME activity.
 */
public final class MainActivity extends Activity {
    private static final String PLAY_STORE_PACKAGE = "com.android.vending";
    private static final String ROOT_MANAGER_PACKAGE = "dev.meomeoplayer.root";
    private static final String BROWSER_PACKAGE = "dev.meomeoplayer.browser";
    private static final String DOCUMENTS_UI_PACKAGE = "com.google.android.documentsui";
    private static final String PREFS_NAME = "meomeoplayer.home";
    private static final String PREF_SHOW_ALL_APPS = "show_all_apps";
    private static final String STATE_QUERY = "meomeo.home.query";
    private static final String STATE_DRAWER_OPEN = "meomeo.home.drawer_open";
    private static final String STATE_HOME_POSITION = "meomeo.home.position";
    private static final String STATE_HOME_TOP = "meomeo.home.top";
    private static final String STATE_HOME_SCROLL_Y = "meomeo.home.scroll_y";
    private static final int UNKNOWN_WALLPAPER_ID = Integer.MIN_VALUE;

    private static final int ICON_NONE = 0;
    private static final int ICON_SETTINGS = 1;
    private static final int ICON_FILES = 2;
    private static final int ICON_ROOT = 3;
    private static final int APP_MENU_OPEN = 1;
    private static final int APP_MENU_INFO = 2;
    private static final int APP_MENU_UNINSTALL = 3;
    private static final int HOME_GRID_COLUMNS = 5;
    private static final int MINIMUM_TILE_TARGET_DP = 48;
    private static final int LAUNCHER_LABEL_MAX_LINES = 2;
    private static final int ICON_CACHE_LIMIT = 96;
    private static final long SEARCH_OPEN_DURATION_MS = 220L;
    private static final long SEARCH_CLOSE_DURATION_MS = 170L;
    private static final float SEARCH_OPEN_SCALE = 0.985f;
    private static final Interpolator SEARCH_MOTION =
            new PathInterpolator(0.20f, 0.80f, 0.20f, 1.0f);

    // These packages remain installed. They are hidden only from the default
    // gaming grid so a fresh guest opens on the tools a user needs most often.
    // The System apps switch exposes the complete launcher set.
    private static final Set<String> DEFAULT_HIDDEN_PACKAGES = new HashSet<>();
    static {
        DEFAULT_HIDDEN_PACKAGES.add("com.android.calendar");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.camera2");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.contacts");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.gallery3d");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.email");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.music");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.browser");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.documentsui");
        DEFAULT_HIDDEN_PACKAGES.add(DOCUMENTS_UI_PACKAGE);
        DEFAULT_HIDDEN_PACKAGES.add("com.google.android.apps.photos");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.deskclock");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.dialer");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.messaging");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.quicksearchbox");
        DEFAULT_HIDDEN_PACKAGES.add("com.android.stk");
        DEFAULT_HIDDEN_PACKAGES.add("org.chromium.webview_shell");
    }

    private PackageManager packageManager;
    private SharedPreferences preferences;
    private final ArrayList<AppEntry> allApps = new ArrayList<>();
    private final ArrayList<AppEntry> visibleApps = new ArrayList<>();
    private AppsAdapter appsAdapter;
    private GridView appsGrid;
    private FrameLayout.LayoutParams appsGridLayout;
    private LinearLayout.LayoutParams compactGridLayout;
    private ScrollView compactHomeScroll;
    private LinearLayout compactHomeContent;
    private FrameLayout compactSearchSlot;
    private FrameLayout compactDockSlot;
    private boolean compactHomeScrollable;
    // The compact launcher keeps a stable 48dp touch target while adapting
    // only the visual glyph to the actual scroll viewport and native label
    // metrics. -1 means that the first measured layout has not run yet.
    private int adaptiveCompactIconDp = -1;
    private int lastCompactGridHeight = -1;
    private LinearLayout favoriteDock;
    private FrameLayout.LayoutParams favoriteDockLayout;
    private WallpaperFrostedChromeView frostedFavoriteDock;
    private EditText searchField;
    private FrameLayout searchOverlay;
    private FrameLayout.LayoutParams searchOverlayLayout;
    private View searchPill;
    private FrameLayout.LayoutParams searchPillLayout;
    private WallpaperFrostedChromeView frostedSearchPill;
    private ImageButton clearSearchButton;
    private TextView emptyState;
    private FrameLayout drawerPanel;
    private GridView drawerGrid;
    private TextView drawerEmptyState;
    private TextView drawerTitle;
    private LinearLayout drawerHeader;
    private View drawerSearchRow;
    private ImageButton drawerHeaderClose;
    private ImageButton drawerCompactClose;
    private View drawerScrim;
    // The drawer is a visual sibling of Home, so its z-order alone does not
    // make the underlying grid modal to accessibility or keyboard focus. Keep
    // the Home focus contract while the drawer owns the interaction surface.
    private View homeFocusBeforeDrawer;
    private boolean drawerAccessibilityModalActive;
    // Each drawer animation owns a generation. A close completion from an
    // interrupted animation must never hide a drawer that was reopened by a
    // subsequent tap or keyboard command.
    private int searchTransitionGeneration;
    // Keep the Home grid measured while the app drawer owns the interaction
    // surface, but remove its descendants from the rendered/accessibility
    // tree. INVISIBLE preserves the compact ScrollView's measured geometry
    // and scroll position; GONE would change that layout contract.
    private int homeGridVisibilityBeforeDrawer = View.VISIBLE;
    private boolean homeGridVisibilityCaptured;
    private FocusBoundaryState homeGridFocusBoundary;
    private FocusBoundaryState compactHomeFocusBoundary;
    private AlertDialog homeSettingsDialog;
    private boolean showAllApps;
    private AppEntry currentPlayStore;
    private View homeRoot;
    private boolean favoriteDockShouldBeVisible;
    private FocusBoundaryState favoriteDockFocusBoundary;
    private int wallpaperInsetTop;
    private int systemBottomInset;
    private int imeBottomInset;
    private int gridBaseTopPadding;
    private int lastGridBottomPadding;
    private int lastGridBottomMargin;
    private int pendingHomePosition;
    private int pendingHomeTop;
    private int pendingHomeScrollY;
    private boolean pendingHomeRestore;
    private boolean darkTheme;
    private int onSurfaceColor;
    private int onSurfaceVariantColor;
    private int surfaceColor;
    private int surfaceContainerColor;
    private int surfaceContainerHighColor;
    private int accentColor;
    private int onAccentColor;
    private boolean opaqueSurfaces;
    private GestureDetector homeGestureDetector;
    private OnBackInvokedCallback homeBackCallback;
    private boolean homeBackCallbackRegistered;
    private ViewTreeObserver homeGlobalLayoutObserver;
    private ViewTreeObserver.OnGlobalLayoutListener homeGlobalLayoutListener;
    // Release builds compile HomeQaBuildConfig.ENABLED as false.  The
    // diagnostic APK enables it from a generated source file only.
    private final HomeQaDiagnostics qaDiagnostics = new HomeQaDiagnostics();
    private final android.os.Handler mainHandler =
            new android.os.Handler(android.os.Looper.getMainLooper());

    private static final class FocusBoundaryState {
        final ViewGroup view;
        final int importantForAccessibility;
        final int descendantFocusability;
        final boolean focusable;
        final boolean focusableInTouchMode;

        FocusBoundaryState(ViewGroup view) {
            this.view = view;
            importantForAccessibility = view.getImportantForAccessibility();
            descendantFocusability = view.getDescendantFocusability();
            focusable = view.isFocusable();
            focusableInTouchMode = view.isFocusableInTouchMode();
        }
    }

    // A launcher icon is a decoded bitmap in most Android packages. Keep a
    // small LRU of ConstantState objects instead of retaining every Drawable.
    private final LinkedHashMap<String, Drawable.ConstantState> iconCache =
            new LinkedHashMap<String, Drawable.ConstantState>(24, 0.75f, true) {
                @Override
                protected boolean removeEldestEntry(
                        Map.Entry<String, Drawable.ConstantState> eldest) {
                    return size() > ICON_CACHE_LIMIT;
                }
            };

    private final Runnable refreshRunnable = new Runnable() {
        @Override
        public void run() {
            if (!isFinishing() && packageManager != null && appsGrid != null) {
                refreshApps();
            }
        }
    };

    private final BroadcastReceiver packageReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String packageName = null;
            if (intent != null && intent.getData() != null) {
                packageName = intent.getData().getSchemeSpecificPart();
            }
            if (packageName != null) {
                invalidateIcon(packageName);
            }
            // Package installers can send several broadcasts in one
            // transaction. Coalesce them into one query on the main loop.
            mainHandler.removeCallbacks(refreshRunnable);
            mainHandler.post(refreshRunnable);
        }
    };
    private boolean packageReceiverRegistered;
    private int observedSystemWallpaperId = UNKNOWN_WALLPAPER_ID;
    private boolean activityStarted;

    /**
     * HOME owns only bounded wallpaper frosting. The platform can turn blur
     * off while this activity remains visible, so these observers update the
     * two chrome views without rebuilding the launcher or touching the guest
     * renderer.
     */
    private final BroadcastReceiver visualStateReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String action = intent == null ? null : intent.getAction();
            if (Intent.ACTION_WALLPAPER_CHANGED.equals(action)) {
                mainHandler.post(() -> {
                    if (!activityStarted || isFinishing() || isDestroyed()) {
                        return;
                    }
                    int currentId = readSystemWallpaperId();
                    if (currentId != UNKNOWN_WALLPAPER_ID) {
                        if (currentId == observedSystemWallpaperId) {
                            return;
                        }
                        observedSystemWallpaperId = currentId;
                    }
                    rebuildHomePreservingState(true);
                });
            } else {
                mainHandler.post(() -> {
                    if (activityStarted && !isFinishing() && !isDestroyed()) {
                        refreshFrostedChrome();
                    }
                });
            }
        }
    };
    private boolean visualStateReceiverRegistered;

    private final ContentObserver blurSettingObserver = new ContentObserver(mainHandler) {
        @Override
        public void onChange(boolean selfChange, Uri uri) {
            super.onChange(selfChange, uri);
            if (activityStarted && !isFinishing() && !isDestroyed()) {
                refreshFrostedChrome();
            }
        }
    };
    private boolean blurSettingObserverRegistered;

    private final Executor mainExecutor = command -> mainHandler.post(command);
    private final AccessibilityManager.HighContrastTextStateChangeListener
            highContrastListener = enabled -> mainHandler.post(() -> {
                if (!activityStarted || isFinishing() || isDestroyed()) {
                    return;
                }
                if (enabled != opaqueSurfaces) {
                    opaqueSurfaces = enabled;
                    refreshSurfaceAppearance();
                } else {
                    refreshFrostedChrome();
                }
            });
    private boolean highContrastListenerRegistered;

    private boolean crossWindowBlurEnabled = true;
    private final Consumer<Boolean> crossWindowBlurListener = enabled -> mainHandler.post(() -> {
        if (!activityStarted || isFinishing() || isDestroyed()) {
            return;
        }
        crossWindowBlurEnabled = Boolean.TRUE.equals(enabled);
        refreshFrostedChrome();
    });
    private boolean crossWindowBlurListenerRegistered;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        packageManager = getPackageManager();
        preferences = getSharedPreferences(PREFS_NAME, MODE_PRIVATE);
        showAllApps = preferences.getBoolean(PREF_SHOW_ALL_APPS, false);
        observedSystemWallpaperId = readSystemWallpaperId();
        resolvePalette();
        opaqueSurfaces = highContrastTextEnabled();
        configureWindow();
        configureActivityTransitions();
        setContentView(buildContent());
        registerHomeGlobalLayoutListener();
        registerBackNavigation();
        hideSystemBars();
        restoreSavedState(savedInstanceState);
    }

    /**
     * The QA surface is a one-shot explicit intent. It never adds a visible
     * Home control, starts a timer, or invalidates a view. A harness can reset
     * the counters, wait its own bounded interval, and request a second
     * snapshot to compare the accumulated event counts.
     */
    private void postQaIntentDump(Intent intent) {
        if (!HomeQaDiagnostics.enabled() || intent == null
                || !HomeQaDiagnostics.ACTION_DUMP.equals(intent.getAction())) {
            return;
        }
        final boolean reset = intent.getBooleanExtra(HomeQaDiagnostics.EXTRA_RESET, false);
        // Do not retain a consumed QA action across a stop/start cycle. This
        // keeps the one-shot contract true when the launcher returns to the
        // foreground without a new harness request.
        Intent consumedIntent = new Intent(intent);
        consumedIntent.setAction(null);
        consumedIntent.removeExtra(HomeQaDiagnostics.EXTRA_RESET);
        setIntent(consumedIntent);
        mainHandler.post(() -> {
            if (!activityStarted || isFinishing() || isDestroyed()) {
                return;
            }
            if (reset) {
                qaDiagnostics.reset();
            }
            qaDiagnostics.dump("explicit_intent");
        });
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        super.onSaveInstanceState(outState);
        if (outState == null) {
            return;
        }
        outState.putString(STATE_QUERY,
                searchField == null ? "" : searchField.getText().toString());
        outState.putBoolean(STATE_DRAWER_OPEN,
                searchOverlay != null && searchOverlay.getVisibility() == View.VISIBLE);
        if (appsGrid != null) {
            outState.putInt(STATE_HOME_POSITION, appsGrid.getFirstVisiblePosition());
            View firstChild = appsGrid.getChildAt(0);
            outState.putInt(STATE_HOME_TOP, firstChild == null ? 0 : firstChild.getTop());
        }
        if (compactHomeScroll != null) {
            outState.putInt(STATE_HOME_SCROLL_Y, Math.max(0, compactHomeScroll.getScrollY()));
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        refreshWallpaperIfChanged();
        if (packageManager != null && appsGrid != null) {
            hideSystemBars();
            refreshHighContrastState(highContrastTextEnabled());
            // Re-evaluate the bounded wallpaper frosting on resume. Power
            // saver, the platform blur switch, and accessibility settings can
            // change while HOME is backgrounded; the view falls back to an
            // opaque tonal surface without rebuilding the launcher.
            refreshFrostedChrome();
            refreshApps();
        }
    }

    @Override
    protected void onDestroy() {
        unregisterHomeGlobalLayoutListener();
        if (homeBackCallbackRegistered && Build.VERSION.SDK_INT >= 33
                && homeBackCallback != null) {
            try {
                getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback(
                        homeBackCallback);
            } catch (RuntimeException ignored) {
                // The dispatcher may already be detached during process teardown.
            }
            homeBackCallbackRegistered = false;
            homeBackCallback = null;
        }
        mainHandler.removeCallbacks(refreshRunnable);
        super.onDestroy();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        if (isHomeNavigationIntent(intent)) {
            resetHomeSurfaceForNavigation();
        }
        postQaIntentDump(intent);
    }

    private boolean isHomeNavigationIntent(Intent intent) {
        return intent != null
                && Intent.ACTION_MAIN.equals(intent.getAction())
                && intent.hasCategory(Intent.CATEGORY_HOME);
    }

    /**
     * Android's HOME intent is a navigation operation, not a request to
     * recreate the launcher. Close transient drawer state and return the
     * single Home surface to its first position while preserving the task.
     */
    private void resetHomeSurfaceForNavigation() {
        boolean drawerVisible = searchOverlay != null
                && searchOverlay.getVisibility() == View.VISIBLE;
        if (drawerVisible) {
            closeSearchOverlay();
        } else if (searchField != null) {
            hideKeyboard(searchField);
            searchField.clearFocus();
            if (searchField.length() > 0) {
                searchField.setText("");
            } else {
                filterApps("");
            }
            updateFavoritesDock();
        }
        if (compactHomeScroll != null) {
            compactHomeScroll.post(() -> compactHomeScroll.scrollTo(0, 0));
        }
        if (appsGrid != null) {
            appsGrid.post(() -> appsGrid.setSelectionFromTop(0, 0));
        }
    }

    private boolean imeIsVisible() {
        if (Build.VERSION.SDK_INT < 30) {
            return false;
        }
        try {
            WindowInsets insets = getWindow().getDecorView().getRootWindowInsets();
            return insets != null && insets.isVisible(WindowInsets.Type.ime());
        } catch (RuntimeException ignored) {
            return false;
        }
    }

    private boolean handleHomeBack() {
        boolean drawerVisible = searchOverlay != null
                && searchOverlay.getVisibility() == View.VISIBLE;
        if (drawerVisible) {
            // The platform IME receives the first Back at its higher callback
            // priority. This guard keeps legacy dispatch and races consistent:
            // dismiss the keyboard first, then close the drawer on the next
            // Back without clearing the query prematurely.
            if (imeIsVisible()) {
                hideKeyboard(searchField);
                return true;
            }
            closeSearchOverlay();
            return true;
        }
        // HOME is the root surface for this task. Consuming Back here keeps it
        // from finishing the launcher and exposing the previous application.
        return true;
    }

    /**
     * The legacy callback covers API 31/32 devices where the predictive-back
     * dispatcher is not available. Keep the same state policy and consume the
     * event so the HOME task remains the root surface.
     */
    @Override
    @SuppressWarnings("deprecation")
    public void onBackPressed() {
        handleHomeBack();
    }

    private void registerBackNavigation() {
        if (Build.VERSION.SDK_INT < 33 || homeBackCallbackRegistered) {
            return;
        }
        homeBackCallback = () -> handleHomeBack();
        getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT, homeBackCallback);
        homeBackCallbackRegistered = true;
    }

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        // The manifest keeps orientation/screen-size changes in this activity
        // so the guest HOME does not lose its task. Rebuild the lightweight
        // view tree with the new density/font/night palette and restore the
        // user's current query and scroll position.
        super.onConfigurationChanged(newConfig);
        rebuildHomePreservingState(true);
    }

    /**
     * Rebuilds the small launcher tree after a configuration or wallpaper
     * change while retaining the user's query, drawer state, and HOME scroll
     * position. WallpaperManager returns a drawable snapshot, so reusing the
     * old frosting view would leave the old wallpaper behind the controls.
     */
    private void rebuildHomePreservingState(boolean restoreDrawer) {
        String query = searchField == null ? "" : searchField.getText().toString();
        boolean drawerWasOpen = restoreDrawer && searchOverlay != null
                && searchOverlay.getVisibility() == View.VISIBLE;
        int homeFirstPosition = appsGrid == null ? 0 : appsGrid.getFirstVisiblePosition();
        View homeFirstChild = appsGrid == null ? null : appsGrid.getChildAt(0);
        int homeFirstTop = homeFirstChild == null ? 0 : homeFirstChild.getTop();
        int homeScrollY = compactHomeScroll == null ? 0 : compactHomeScroll.getScrollY();
        int drawerFirstPosition = drawerGrid == null ? 0 : drawerGrid.getFirstVisiblePosition();
        View drawerFirstChild = drawerGrid == null ? null : drawerGrid.getChildAt(0);
        int drawerFirstTop = drawerFirstChild == null ? 0 : drawerFirstChild.getTop();

        resolvePalette();
        opaqueSurfaces = highContrastTextEnabled();
        configureWindow();
        configureActivityTransitions();
        unregisterHomeGlobalLayoutListener();
        setContentView(buildContent());
        registerHomeGlobalLayoutListener();
        hideSystemBars();
        refreshApps();
        if (query.length() > 0 && searchField != null) {
            searchField.setText(query);
            searchField.setSelection(searchField.length());
        }
        if (drawerWasOpen) {
            openSearchOverlay();
        }
        final int restorePosition = homeFirstPosition;
        final int restoreTop = homeFirstTop;
        final View expectedHomeRoot = homeRoot;
        final GridView restoreHomeGrid = appsGrid;
        final ScrollView restoreCompactHomeScroll = compactHomeScroll;
        final GridView restoreDrawerGrid = drawerGrid;
        if (restoreHomeGrid != null && restorePosition > 0) {
            restoreHomeGrid.post(() -> {
                if (homeRoot != expectedHomeRoot || appsGrid != restoreHomeGrid
                        || isFinishing() || isDestroyed()) {
                    return;
                }
                restoreHomeGrid.setSelectionFromTop(restorePosition, restoreTop);
            });
        }
        final int restoreScrollY = homeScrollY;
        if (restoreCompactHomeScroll != null && restoreScrollY > 0) {
            restoreCompactHomeScroll.post(() -> {
                if (homeRoot != expectedHomeRoot
                        || compactHomeScroll != restoreCompactHomeScroll
                        || isFinishing() || isDestroyed()) {
                    return;
                }
                restoreCompactHomeScroll.scrollTo(0, restoreScrollY);
            });
        }
        final int restoreDrawerPosition = drawerFirstPosition;
        final int restoreDrawerTop = drawerFirstTop;
        if (drawerWasOpen && restoreDrawerGrid != null && restoreDrawerPosition > 0) {
            restoreDrawerGrid.post(() -> {
                if (homeRoot != expectedHomeRoot || drawerGrid != restoreDrawerGrid
                        || isFinishing() || isDestroyed()) {
                    return;
                }
                restoreDrawerGrid.setSelectionFromTop(restoreDrawerPosition, restoreDrawerTop);
            });
        }
    }

    /**
     * Registers the Home traversal observer after the new content root is
     * installed in the window. setContentView may run before the window has
     * attached the root, so the observer can initially be the root's floating
     * observer; Android merges it into the window observer on attach, so the
     * observer and listener must be retained for later removal.
     */
    private void registerHomeGlobalLayoutListener() {
        unregisterHomeGlobalLayoutListener();
        final View observedRoot = homeRoot;
        if (observedRoot == null) {
            return;
        }
        final ViewTreeObserver observer = observedRoot.getViewTreeObserver();
        if (!observer.isAlive()) {
            return;
        }
        final ViewTreeObserver.OnGlobalLayoutListener listener = () -> {
            if (observedRoot != homeRoot || isFinishing() || isDestroyed()) {
                qaDiagnostics.countGlobalLayoutListener("stale_ignored");
                return;
            }
            qaDiagnostics.countGlobalLayout();
            refreshAdaptiveColumns(observedRoot);
            refreshCompactIconBudget();
            refreshCompactHomeGridHeight();
            refreshCompactHomeContentHeight();
            refreshDrawerChrome();
            refreshGridProtection(observedRoot);
        };
        observer.addOnGlobalLayoutListener(listener);
        homeGlobalLayoutObserver = observer;
        homeGlobalLayoutListener = listener;
        qaDiagnostics.countGlobalLayoutListener("registered");
    }

    /**
     * Removes the observer from the current live window observer before the
     * content root is replaced. If registration happened before attach, the
     * original floating observer is killed by ViewTreeObserver.merge(); the
     * retained observer is then the live window observer. If that reference is
     * no longer alive, resolve the current root's live observer rather than
     * removing only from a stale floating observer.
     */
    private void unregisterHomeGlobalLayoutListener() {
        final ViewTreeObserver.OnGlobalLayoutListener listener =
                homeGlobalLayoutListener;
        if (listener == null) {
            return;
        }
        ViewTreeObserver observer = homeGlobalLayoutObserver;
        if (observer == null || !observer.isAlive()) {
            final View currentRoot = homeRoot;
            if (currentRoot != null) {
                ViewTreeObserver currentObserver = currentRoot.getViewTreeObserver();
                if (currentObserver.isAlive()) {
                    observer = currentObserver;
                }
            }
        }
        homeGlobalLayoutListener = null;
        homeGlobalLayoutObserver = null;
        if (observer != null && observer.isAlive()) {
            observer.removeOnGlobalLayoutListener(listener);
            qaDiagnostics.countGlobalLayoutListener("unregistered");
        }
    }

    private void refreshHighContrastState(boolean enabled) {
        if (enabled != opaqueSurfaces) {
            opaqueSurfaces = enabled;
            refreshSurfaceAppearance();
        } else {
            refreshFrostedChrome();
        }
    }

    private int readSystemWallpaperId() {
        if (Build.VERSION.SDK_INT < 24) {
            return UNKNOWN_WALLPAPER_ID;
        }
        try {
            return WallpaperManager.getInstance(this).getWallpaperId(
                    WallpaperManager.FLAG_SYSTEM);
        } catch (RuntimeException ignored) {
            // A restricted/headless guest may deny wallpaper metadata. The
            // foreground broadcast path still reloads when it can observe the
            // change, and the next successful sample establishes a baseline.
            return UNKNOWN_WALLPAPER_ID;
        }
    }

    private void refreshWallpaperIfChanged() {
        if (!activityStarted || isFinishing() || isDestroyed()) {
            return;
        }
        int currentId = readSystemWallpaperId();
        if (currentId == UNKNOWN_WALLPAPER_ID) {
            return;
        }
        if (observedSystemWallpaperId == UNKNOWN_WALLPAPER_ID) {
            observedSystemWallpaperId = currentId;
            return;
        }
        if (currentId != observedSystemWallpaperId) {
            observedSystemWallpaperId = currentId;
            rebuildHomePreservingState(true);
        }
    }

    private void restoreSavedState(Bundle savedInstanceState) {
        if (savedInstanceState == null) {
            return;
        }
        String query = savedInstanceState.getString(STATE_QUERY, "");
        if (searchField != null && query.length() > 0) {
            searchField.setText(query);
            searchField.setSelection(searchField.length());
        }
        if (savedInstanceState.getBoolean(STATE_DRAWER_OPEN, false)) {
            // Recreate the same native drawer and focus state after a density,
            // font-scale, night-mode or process recreation. The existing
            // openSearchOverlay path also restores the IME focus affordance.
            openSearchOverlay();
        }
        pendingHomePosition = Math.max(0,
                savedInstanceState.getInt(STATE_HOME_POSITION, 0));
        pendingHomeTop = savedInstanceState.getInt(STATE_HOME_TOP, 0);
        pendingHomeScrollY = Math.max(0,
                savedInstanceState.getInt(STATE_HOME_SCROLL_Y, 0));
        pendingHomeRestore = pendingHomePosition > 0;
        restorePendingHomePosition();
        if (compactHomeScroll != null && pendingHomeScrollY > 0) {
            final int restoreScrollY = pendingHomeScrollY;
            compactHomeScroll.post(() -> {
                compactHomeScroll.scrollTo(0, restoreScrollY);
                pendingHomeScrollY = 0;
            });
        }
    }

    @Override
    protected void onStart() {
        super.onStart();
        activityStarted = true;
        postQaIntentDump(getIntent());
        if (!packageReceiverRegistered) {
            IntentFilter filter = new IntentFilter();
            filter.addAction(Intent.ACTION_PACKAGE_ADDED);
            filter.addAction(Intent.ACTION_PACKAGE_CHANGED);
            filter.addAction(Intent.ACTION_PACKAGE_REMOVED);
            filter.addDataScheme("package");
            if (Build.VERSION.SDK_INT >= 33) {
                registerReceiver(packageReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
            } else {
                registerReceiver(packageReceiver, filter);
            }
            packageReceiverRegistered = true;
        }
        registerVisualStateObservers();
        refreshWallpaperIfChanged();
    }

    @Override
    protected void onStop() {
        activityStarted = false;
        mainHandler.removeCallbacks(refreshRunnable);
        if (packageReceiverRegistered) {
            unregisterReceiver(packageReceiver);
            packageReceiverRegistered = false;
        }
        unregisterVisualStateObservers();
        super.onStop();
    }

    private void registerVisualStateObservers() {
        if (!visualStateReceiverRegistered) {
            IntentFilter filter = new IntentFilter();
            filter.addAction(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED);
            filter.addAction(Intent.ACTION_WALLPAPER_CHANGED);
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    registerReceiver(visualStateReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
                } else {
                    registerReceiver(visualStateReceiver, filter);
                }
                visualStateReceiverRegistered = true;
            } catch (RuntimeException ignored) {
                // A restricted guest may reject one protected broadcast. The
                // content observer and onResume sample still keep frosting
                // state correct when the activity can be resumed.
            }
        }

        if (!blurSettingObserverRegistered) {
            try {
                getContentResolver().registerContentObserver(
                        Settings.Global.getUriFor("disable_window_blurs"),
                        false, blurSettingObserver);
                blurSettingObserverRegistered = true;
            } catch (RuntimeException ignored) {
                // A restricted guest may deny observation. onResume still
                // performs a fresh read before drawing the next surface.
            }
        }

        if (!highContrastListenerRegistered && Build.VERSION.SDK_INT >= 36) {
            try {
                AccessibilityManager manager = (AccessibilityManager) getSystemService(
                        Context.ACCESSIBILITY_SERVICE);
                if (manager != null) {
                    manager.addHighContrastTextStateChangeListener(
                            mainExecutor, highContrastListener);
                    highContrastListenerRegistered = true;
                }
            } catch (RuntimeException ignored) {
                // The state is still sampled from onResume on builds where
                // this flagged listener is unavailable.
            }
        }

        if (!crossWindowBlurListenerRegistered && Build.VERSION.SDK_INT >= 31) {
            try {
                WindowManager manager = getWindowManager();
                crossWindowBlurEnabled = manager.isCrossWindowBlurEnabled();
                manager.addCrossWindowBlurEnabledListener(crossWindowBlurListener);
                crossWindowBlurListenerRegistered = true;
            } catch (RuntimeException ignored) {
                // RenderEffect remains guarded by the hardware canvas and the
                // explicit power/global blur checks below.
            }
        }
        refreshHighContrastState(highContrastTextEnabled());
        refreshFrostedChrome();
    }

    private void unregisterVisualStateObservers() {
        if (visualStateReceiverRegistered) {
            try {
                unregisterReceiver(visualStateReceiver);
            } catch (RuntimeException ignored) {
                // The system may have removed a protected receiver already.
            }
            visualStateReceiverRegistered = false;
        }
        if (blurSettingObserverRegistered) {
            try {
                getContentResolver().unregisterContentObserver(blurSettingObserver);
            } catch (RuntimeException ignored) {
                // The observer may already have been removed by the guest.
            }
            blurSettingObserverRegistered = false;
        }
        if (highContrastListenerRegistered && Build.VERSION.SDK_INT >= 36) {
            try {
                AccessibilityManager manager = (AccessibilityManager) getSystemService(
                        Context.ACCESSIBILITY_SERVICE);
                if (manager != null) {
                    manager.removeHighContrastTextStateChangeListener(highContrastListener);
                }
            } catch (RuntimeException ignored) {
                // Nothing else is retained by HOME when the activity stops.
            }
            highContrastListenerRegistered = false;
        }
        if (crossWindowBlurListenerRegistered && Build.VERSION.SDK_INT >= 31) {
            try {
                getWindowManager().removeCrossWindowBlurEnabledListener(
                        crossWindowBlurListener);
            } catch (RuntimeException ignored) {
                // The platform may remove the listener during window teardown.
            }
            crossWindowBlurListenerRegistered = false;
        }
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) {
            // Android navigation is hidden; the host toolbar owns the physical
            // Back/Home/Recent controls. Leave the status bar available over
            // the wallpaper so time and connectivity remain legible.
            hideSystemBars();
        }
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        if (event.getAction() == KeyEvent.ACTION_DOWN) {
            boolean focusShortcut = event.getKeyCode() == KeyEvent.KEYCODE_K
                    && event.isCtrlPressed();
            boolean slashShortcut = event.getKeyCode() == KeyEvent.KEYCODE_SLASH
                    && searchField != null
                    && !searchField.hasFocus();
            if (focusShortcut || slashShortcut) {
                openSearchOverlay();
                return true;
            }
            if (event.getKeyCode() == KeyEvent.KEYCODE_ESCAPE && searchField != null
                    && (searchOverlay != null && searchOverlay.getVisibility() == View.VISIBLE)) {
                if (searchField.length() > 0) {
                    searchField.setText("");
                } else {
                    closeSearchOverlay();
                }
                return true;
            }
        }
        return super.dispatchKeyEvent(event);
    }

    private void configureWindow() {
        Window window = getWindow();
        window.setStatusBarColor(Color.TRANSPARENT);
        window.setNavigationBarColor(Color.TRANSPARENT);
        if (Build.VERSION.SDK_INT >= 28) {
            window.setNavigationBarDividerColor(Color.TRANSPARENT);
        }
        if (Build.VERSION.SDK_INT >= 29) {
            window.setNavigationBarContrastEnforced(false);
            window.setStatusBarContrastEnforced(false);
        }
        if (Build.VERSION.SDK_INT >= 30) {
            // Do not ask PhoneWindow for its insets controller here. On the
            // first onCreate pass Android may not have installed a DecorView
            // yet, and Android 16's PhoneWindow implementation dereferences
            // that view while resolving getInsetsController(). The window
            // flags below are safe before content is attached; status-bar
            // appearance and navigation-inset hiding are applied by
            // hideSystemBars() after
            // setContentView (and again when focus returns).
            window.setDecorFitsSystemWindows(false);
        }
        window.setSoftInputMode(
                android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
                        | android.view.WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN);
    }

    private void hideSystemBars() {
        Window window = getWindow();
        View decor = null;
        try {
            // Calling getDecorView first ensures the controller lookup happens
            // only after the window owns a decor. The extra guard keeps focus
            // callbacks harmless during teardown/configuration replacement.
            decor = window.getDecorView();
        } catch (RuntimeException ignored) {
            return;
        }
        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController controller = null;
            try {
                controller = window.getInsetsController();
            } catch (RuntimeException ignored) {
                // A focus callback can race a decor replacement. The legacy
                // layout flags below still preserve edge-to-edge geometry
                // while the controller is temporarily unavailable.
            }
            if (controller != null) {
                controller.setSystemBarsAppearance(
                        // The HOME canvas is a photograph in both themes.
                        // Keep status icons light over its top scrim instead
                        // of selecting black icons from the dynamic palette.
                        0,
                        WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS);
                controller.hide(WindowInsets.Type.navigationBars());
            }
        }
        if (decor != null) {
            // Keep the legacy path layout-only. The managed product overlay
            // and qemu.hw.mainkeys=1 own navigation-bar absence; this
            // activity must not opt into deprecated immersive navigation
            // behavior or ask Android to reveal bars from an edge swipe.
            decor.setSystemUiVisibility(
                    View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                            | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                            | View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
        }
    }

    /**
     * Android's system dynamic palette is the source of truth for launcher
     * surfaces. It follows the wallpaper-derived Monet palette when the guest
     * image exposes it, and the neutral fallback keeps a minimal/headless
     * image readable without introducing a second product colour system.
     */
    private void resolvePalette() {
        int uiMode = getResources().getConfiguration().uiMode
                & Configuration.UI_MODE_NIGHT_MASK;
        darkTheme = uiMode != Configuration.UI_MODE_NIGHT_NO;
        int fallbackSurface = darkTheme ? Color.rgb(29, 27, 32) : Color.rgb(248, 246, 251);
        int fallbackContainer = darkTheme ? Color.rgb(48, 45, 53) : Color.rgb(238, 234, 242);
        int fallbackContainerHigh = darkTheme ? Color.rgb(65, 61, 72) : Color.rgb(226, 220, 231);
        int fallbackOnSurface = darkTheme ? Color.rgb(235, 225, 229) : Color.rgb(31, 29, 34);
        int fallbackVariant = darkTheme ? Color.rgb(205, 194, 200) : Color.rgb(76, 70, 80);
        int fallbackAccent = darkTheme ? Color.rgb(211, 188, 255) : Color.rgb(99, 64, 160);
        int fallbackOnAccent = darkTheme ? Color.rgb(52, 24, 87) : Color.WHITE;
        surfaceColor = dynamicColor(darkTheme
                ? android.R.color.system_surface_dark : android.R.color.system_surface_light,
                fallbackSurface);
        surfaceContainerColor = dynamicColor(darkTheme
                ? android.R.color.system_surface_container_dark
                : android.R.color.system_surface_container_light, fallbackContainer);
        surfaceContainerHighColor = dynamicColor(darkTheme
                ? android.R.color.system_surface_container_high_dark
                : android.R.color.system_surface_container_high_light,
                fallbackContainerHigh);
        onSurfaceColor = dynamicColor(darkTheme
                ? android.R.color.system_neutral1_100
                : android.R.color.system_neutral1_900, fallbackOnSurface);
        onSurfaceVariantColor = dynamicColor(darkTheme
                ? android.R.color.system_neutral2_200
                : android.R.color.system_neutral2_700, fallbackVariant);
        accentColor = dynamicColor(darkTheme
                ? android.R.color.system_accent1_200
                : android.R.color.system_accent1_600, fallbackAccent);
        onAccentColor = dynamicColor(darkTheme
                ? android.R.color.system_accent1_800
                : android.R.color.system_accent1_0, fallbackOnAccent);
    }

    private int dynamicColor(int resourceId, int fallback) {
        try {
            return getResources().getColor(resourceId);
        } catch (RuntimeException ignored) {
            return fallback;
        }
    }

    private int withAlpha(int color, int alpha) {
        return Color.argb(alpha, Color.red(color), Color.green(color), Color.blue(color));
    }

    /**
     * High-contrast text mode gets stable opaque navigation surfaces. Search
     * and the dock retain their bounded alpha materials over the wallpaper;
     * the drawer panel stays opaque so a Home tile can never bleed through a
     * filtered result or its text.
     */
    private int surfaceAlpha(int normalAlpha) {
        return opaqueSurfaces ? 255 : normalAlpha;
    }

    private boolean highContrastTextEnabled() {
        try {
            AccessibilityManager manager = (AccessibilityManager) getSystemService(
                    Context.ACCESSIBILITY_SERVICE);
            return manager != null && manager.isHighContrastTextEnabled();
        } catch (RuntimeException ignored) {
            return false;
        }
    }

    private void refreshSurfaceAppearance() {
        if (searchPill != null) {
            searchPill.setBackground(interactiveBackground(
                    withAlpha(surfaceContainerHighColor, surfaceAlpha(176)),
                    withAlpha(accentColor, darkTheme ? 190 : 42),
                    withAlpha(accentColor, 110), dp(homeSurfaceRadiusDp())));
        }
        if (drawerPanel != null) {
            drawerPanel.setBackground(roundRect(
                    withAlpha(surfaceColor, 255), dp(homeSurfaceRadiusDp())));
        }
        if (drawerSearchRow != null) {
            drawerSearchRow.setBackground(interactiveBackground(
                    withAlpha(surfaceContainerColor, surfaceAlpha(246)),
                    withAlpha(surfaceContainerHighColor, surfaceAlpha(246)),
                    withAlpha(accentColor, 100), dp(homeSurfaceRadiusDp())));
        }
        if (favoriteDock != null) {
            favoriteDock.setBackground(roundRect(
                    withAlpha(surfaceContainerColor, surfaceAlpha(168)), dp(homeSurfaceRadiusDp())));
        }
        refreshFrostedChrome();
        if (appsAdapter != null) {
            qaDiagnostics.countLayoutMutation("compact", "adapter_rebind");
            appsAdapter.notifyDataSetChanged();
        }
    }

    /**
     * Refreshes the two small HOME materials that may use a GPU-only
     * wallpaper backdrop. The effect is deliberately bounded to the fixed
     * search/dock surfaces; the app drawer remains a readable tonal panel.
     */
    private void refreshFrostedChrome() {
        if (frostedFavoriteDock != null) {
            frostedFavoriteDock.setColors(
                    darkTheme ? Color.rgb(48, 45, 53) : Color.rgb(238, 234, 242),
                    withAlpha(surfaceContainerColor, 72),
                    withAlpha(Color.WHITE, darkTheme ? 76 : 112));
            frostedFavoriteDock.refreshEffectMode(opaqueSurfaces);
        }
        if (frostedSearchPill != null) {
            frostedSearchPill.setColors(
                    darkTheme ? Color.rgb(65, 61, 72) : Color.rgb(226, 220, 231),
                    withAlpha(surfaceContainerHighColor, 68),
                    withAlpha(Color.WHITE, darkTheme ? 76 : 112));
            frostedSearchPill.refreshEffectMode(opaqueSurfaces);
        }
    }

    private WallpaperFrostedChromeView buildFrostedChrome(
            Drawable wallpaper, int fallbackColor, int overlayColor,
            int edgeColor, int radius) {
        WallpaperFrostedChromeView view = new WallpaperFrostedChromeView(
                wallpaper, fallbackColor, overlayColor, edgeColor, radius);
        view.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        view.setClickable(false);
        view.setFocusable(false);
        return view;
    }

    private FrameLayout.LayoutParams frostedPlaceholderLayout() {
        FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(
                1, 1, Gravity.TOP | Gravity.LEFT);
        params.leftMargin = 0;
        params.topMargin = 0;
        return params;
    }

    /**
     * A custom View with no intrinsic size is measured as the available
     * FrameLayout width when given WRAP_CONTENT. Bind the non-interactive
     * frosting layer to the already-laid-out control instead of cloning the
     * control's WRAP_CONTENT params. The control keeps its own gravity and
     * layout contract; only the frosting layer receives absolute physical
     * bounds in the same parent coordinate space.
     */
    private void bindFrostedToControl(View control,
            WallpaperFrostedChromeView frostedView) {
        if (control == null || frostedView == null) {
            return;
        }
        frostedView.setVisibility(View.INVISIBLE);
        control.addOnLayoutChangeListener((view, left, top, right, bottom,
                oldLeft, oldTop, oldRight, oldBottom) ->
                syncFrostedBounds(view, frostedView));
        control.post(() -> syncFrostedBounds(control, frostedView));
    }

    private void syncFrostedBounds(View control,
            WallpaperFrostedChromeView frostedView) {
        if (control == null || frostedView == null) {
            return;
        }
        String qaTarget = qaFrostedTarget(control);
        if (control.getVisibility() != View.VISIBLE) {
            // A GONE control has no meaningful physical bounds. Mirror its
            // state immediately instead of leaving the previous frosting
            // rectangle visible for one layout pass.
            frostedView.setVisibility(control.getVisibility());
            qaDiagnostics.countFrostedSync(qaTarget, "hidden");
            return;
        }
        if (control.getWidth() <= 0 || control.getHeight() <= 0) {
            qaDiagnostics.countFrostedSync(qaTarget, "unlaid_out");
            return;
        }
        ViewGroup.LayoutParams rawParams = frostedView.getLayoutParams();
        int left = control.getLeft();
        int top = control.getTop();
        FrameLayout.LayoutParams params = rawParams instanceof FrameLayout.LayoutParams
                ? (FrameLayout.LayoutParams) rawParams : null;
        // This layer is positioned in physical parent coordinates. Relative
        // margins are deliberately excluded: FrameLayout resolves start/end
        // differently in RTL and would otherwise overwrite the physical
        // leftMargin used by Gravity.LEFT. Create a clean params object when
        // an older/reused one still carries relative-margin state.
        boolean correct = params != null
                && !params.isMarginRelative()
                && params.width == control.getWidth()
                && params.height == control.getHeight()
                && params.gravity == (Gravity.TOP | Gravity.LEFT)
                && params.leftMargin == left
                && params.topMargin == top
                && params.rightMargin == 0
                && params.bottomMargin == 0;
        if (!correct) {
            params = new FrameLayout.LayoutParams(
                    control.getWidth(), control.getHeight(),
                    Gravity.TOP | Gravity.LEFT);
            params.leftMargin = left;
            params.topMargin = top;
            frostedView.setLayoutParams(params);
            qaDiagnostics.countFrostedSync(qaTarget, "changed");
        } else {
            qaDiagnostics.countFrostedSync(qaTarget, "same");
        }
        frostedView.setVisibility(View.VISIBLE);
    }

    private String qaFrostedTarget(View control) {
        if (control == favoriteDock) {
            return "favorite_dock";
        }
        if (control == searchPill) {
            return "search_pill";
        }
        return "other";
    }

    private View buildContent() {
        // The view tree is rebuilt for orientation, density, font-scale and
        // night-mode changes. Force the first layout pass to recompute the
        // protected grid viewport for the new root and fixed-control bounds.
        lastGridBottomPadding = -1;
        lastGridBottomMargin = -1;
        lastCompactGridHeight = -1;
        adaptiveCompactIconDp = -1;
        systemBottomInset = 0;
        imeBottomInset = 0;
        compactHomeScrollable = compactHomeUsesScrollContent();
        compactGridLayout = null;
        compactHomeScroll = null;
        compactHomeContent = null;
        compactSearchSlot = null;
        compactDockSlot = null;
        homeRoot = null;
        favoriteDockShouldBeVisible = false;
        // Configuration/wallpaper rebuilds replace the old tree. The new
        // Home grid must start with its native focus contract; an open drawer
        // is reapplied by openSearchOverlay() after the new tree is attached.
        drawerAccessibilityModalActive = false;
        homeFocusBeforeDrawer = null;
        homeGridFocusBoundary = null;
        compactHomeFocusBoundary = null;
        favoriteDockFocusBoundary = null;
        final FrameLayout root = new FrameLayout(this);
        homeRoot = root;
        Drawable wallpaper = loadWallpaper();
        root.setBackground(new WallpaperBackdropDrawable(
                wallpaper, darkTheme ? Color.rgb(10, 10, 12) : Color.rgb(243, 241, 245)));
        root.setFocusableInTouchMode(true);

        // The source wallpaper remains the visual surface. These scrims only
        // protect the white canvas labels and bottom controls from the
        // supplied photograph's high-contrast areas; they do not replace or
        // tint the wallpaper. The top scrim is consistent in both themes
        // because the HOME canvas always uses light status icons.
        View topScrim = new View(this);
        topScrim.setBackground(verticalGradient(
                withAlpha(Color.BLACK, 116), Color.TRANSPARENT));
        topScrim.setClickable(false);
        root.addView(topScrim, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(148), Gravity.TOP));

        View bottomScrim = new View(this);
        bottomScrim.setBackground(verticalGradient(
                Color.TRANSPARENT, withAlpha(Color.BLACK, 130)));
        bottomScrim.setClickable(false);
        FrameLayout.LayoutParams bottomScrimParams = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(260), Gravity.BOTTOM);
        root.addView(bottomScrim, bottomScrimParams);

        appsGrid = new HomeGridView(this);
        // Pixel-style launcher rhythm: five columns on a normally wide HOME
        // page. refreshAdaptiveColumns() keeps that default but remeasures a
        // stable native caption whenever the laid-out width or font metrics
        // change, so high accessibility text can move the grid to four or
        // three columns without shrinking the 48dp target.
        appsGrid.setNumColumns(HOME_GRID_COLUMNS);
        appsGrid.setColumnWidth(dp(48));
        appsGrid.setStretchMode(GridView.STRETCH_COLUMN_WIDTH);
        appsGrid.setHorizontalSpacing(dp(8));
        appsGrid.setVerticalSpacing(dp(ultraCompactLauncher() ? 8 : 16));
        // Insets are added from WindowInsets below. The regular composition
        // keeps its 18dp first-row rhythm; the compact content flow reduces
        // only its edge padding to 2dp without adding a fake title bar.
        appsGrid.setPadding(dp(24), compactHomeScrollable
                ? dp(compactHomeGridEdgePaddingTopDp()) : dp(homeGridTopPaddingDp()),
                dp(24), compactHomeScrollable
                        ? dp(compactHomeGridEdgePaddingBottomDp()) : dp(24));
        // The grid has its own viewport above the fixed HOME controls. Clip
        // child drawing to that viewport so a scrolled tile can never paint
        // under the dock or the search affordance.
        appsGrid.setClipToPadding(true);
        appsGrid.setClipChildren(true);
        appsGrid.setGravity(Gravity.TOP | Gravity.CENTER_HORIZONTAL);
        appsGrid.setSelector(android.R.color.transparent);
        appsGrid.setVerticalScrollBarEnabled(false);
        appsGrid.setNestedScrollingEnabled(!compactHomeScrollable);
        if (compactHomeScrollable) {
            // The outer Home ScrollView owns the vertical gesture in the
            // overflow layout. The GridView remains a real clickable adapter
            // surface, but it is measured to its full row content below.
            appsGrid.setOverScrollMode(View.OVER_SCROLL_NEVER);
        }
        appsGrid.setFocusable(true);
        appsAdapter = new AppsAdapter(this);
        appsGrid.setAdapter(appsAdapter);
        appsGrid.setLongClickable(true);
        appsGrid.setOnLongClickListener(view -> {
            openHomeSettingsPopup();
            return true;
        });
        if (!compactHomeScrollable) {
            appsGridLayout = new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT);
            appsGridLayout.gravity = Gravity.TOP | Gravity.START;
            root.addView(appsGrid, appsGridLayout);
        } else {
            appsGridLayout = null;
        }
        gridBaseTopPadding = dp(homeGridTopPaddingDp());

        homeGestureDetector = new GestureDetector(this, new GestureDetector.SimpleOnGestureListener() {
            @Override
            public boolean onDown(android.view.MotionEvent event) {
                return true;
            }

            @Override
            public boolean onFling(android.view.MotionEvent first,
                    android.view.MotionEvent second, float velocityX, float velocityY) {
                if (first != null && second != null
                        && first.getY() - second.getY() > dp(72)
                        && Math.abs(velocityY) > Math.abs(velocityX)) {
                    openSearchOverlay();
                    return true;
                }
                return false;
            }
        });
        appsGrid.setOnTouchListener((view, event) -> {
            if (!compactHomeScrollable && homeGestureDetector != null) {
                homeGestureDetector.onTouchEvent(event);
            }
            // Let GridView keep ownership of taps, keyboard focus, and the
            // native ripple while the detector observes regular Home flings.
            return false;
        });

        favoriteDock = buildFavoritesDock();
        favoriteDockLayout = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, dp(dockHeightDp()),
                Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        favoriteDockLayout.bottomMargin = dp(compactHomeScrollable
                ? compactHomeDockBottomMarginDp() : dockBottomMarginDp());
        frostedFavoriteDock = buildFrostedChrome(
                wallpaper,
                darkTheme ? Color.rgb(48, 45, 53) : Color.rgb(238, 234, 242),
                withAlpha(surfaceContainerColor, 72),
                withAlpha(Color.WHITE, darkTheme ? 76 : 112),
                dp(homeSurfaceRadiusDp()));

        searchPill = buildSearchPill();
        boolean compactSearchIconOnly = compactSearchIconOnly();
        searchPillLayout = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                compactHomeScrollable
                        ? (compactSearchIconOnly
                                ? (Gravity.TOP | Gravity.END)
                                : (Gravity.TOP | Gravity.CENTER_HORIZONTAL))
                        : (Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL));
        searchPillLayout.topMargin = compactHomeScrollable
                ? dp(compactHomeSearchTopMarginDp()) : 0;
        if (compactSearchIconOnly) {
            searchPillLayout.setMarginEnd(dp(8));
        }
        searchPillLayout.bottomMargin = compactHomeScrollable ? 0 : dp(106);
        frostedSearchPill = buildFrostedChrome(
                wallpaper,
                darkTheme ? Color.rgb(65, 61, 72) : Color.rgb(226, 220, 231),
                withAlpha(surfaceContainerHighColor, 68),
                withAlpha(Color.WHITE, darkTheme ? 76 : 112),
                dp(homeSurfaceRadiusDp()));
        if (!compactHomeScrollable) {
            root.addView(frostedFavoriteDock, frostedPlaceholderLayout());
            root.addView(favoriteDock, favoriteDockLayout);
            bindFrostedToControl(favoriteDock, frostedFavoriteDock);
            root.addView(frostedSearchPill, frostedPlaceholderLayout());
            root.addView(searchPill, searchPillLayout);
            bindFrostedToControl(searchPill, frostedSearchPill);
        } else {
            buildCompactHomeScroll(root);
        }

        searchOverlayLayout = searchOverlayParams();
        root.addView(buildSearchOverlay(), searchOverlayLayout);

        emptyState = label("No apps to show", 14, Color.WHITE);
        emptyState.setGravity(Gravity.CENTER);
        emptyState.setShadowLayer(dp(3), 0, dp(2), Color.BLACK);
        emptyState.setContentDescription("No apps to show");
        emptyState.setVisibility(View.GONE);
        emptyState.setPadding(dp(16), dp(8), dp(16), dp(8));
        FrameLayout.LayoutParams emptyParams = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER);
        emptyParams.leftMargin = dp(16);
        emptyParams.rightMargin = dp(16);
        root.addView(emptyState, emptyParams);

        // A long press on an unused HOME surface opens launcher preferences.
        // Normal taps and the normal Settings tile still launch Android
        // Settings; the launcher never hijacks that ordinary action.
        root.setLongClickable(true);
        root.setOnLongClickListener(view -> {
            openHomeSettingsPopup();
            return true;
        });

        root.setOnApplyWindowInsetsListener((view, insets) -> {
            if (root != homeRoot || isFinishing() || isDestroyed()) {
                return insets;
            }
            qaDiagnostics.countWindowInsets();
            int[] safeInsets = safeContentInsets(insets);
            int leftInset = safeInsets[0];
            wallpaperInsetTop = safeInsets[1];
            int rightInset = safeInsets[2];
            int bottomInset = safeInsets[3];
            systemBottomInset = bottomInset;
            gridBaseTopPadding = dp(homeGridTopPaddingDp()) + wallpaperInsetTop;
            if (compactHomeScrollable) {
                // Compact Home uses independent top Search, middle grid, and
                // bottom dock regions. Keep each region in the same inset
                // coordinate system instead of scaling any guest density.
                int compactTopInset = Math.max(wallpaperInsetTop,
                        dp(statusBarInsetEstimateDp()));
                if (compactHomeScroll != null) {
                    // Android 16 edge-to-edge may report a zero top system-bar
                    // inset even while the status icons are painted over the
                    // guest. Keep a small native status-bar safe area in the
                    // compact flow; use the actual cutout/inset when it is
                    // larger rather than moving content under the clock.
                    qaDiagnostics.countLayoutMutation("insets", "compact_scroll_padding");
                    compactHomeScroll.setPadding(leftInset, 0, rightInset, 0);
                }
                if (compactSearchSlot != null) {
                    ViewGroup.LayoutParams rawSearchParams = compactSearchSlot.getLayoutParams();
                    if (rawSearchParams instanceof FrameLayout.LayoutParams) {
                        FrameLayout.LayoutParams searchParams =
                                (FrameLayout.LayoutParams) rawSearchParams;
                        searchParams.topMargin = compactTopInset;
                        qaDiagnostics.countLayoutMutation("insets", "compact_search_layout");
                        compactSearchSlot.setLayoutParams(searchParams);
                    }
                }
                if (compactSearchIconOnly() && searchPillLayout != null && searchPill != null) {
                    // The compact header is aligned to the trailing safe edge,
                    // while the scroll viewport already carries the matching
                    // physical insets. Keep the 48dp target out of a display
                    // cutout without changing its logical size.
                    searchPillLayout.setMarginEnd(dp(8) + rightInset);
                    qaDiagnostics.countLayoutMutation("insets", "compact_search_safe_edge");
                    searchPill.setLayoutParams(searchPillLayout);
                }
                // The dock is fixed to the Home viewport in overflow mode.
                // Reserve its safe-area position independently from the
                // scrolled Search/grid content so a large font cannot clip
                // the dock or move it below the guest window.
                if (compactDockSlot != null) {
                    ViewGroup.LayoutParams rawDockParams = compactDockSlot.getLayoutParams();
                    if (rawDockParams instanceof FrameLayout.LayoutParams) {
                        FrameLayout.LayoutParams dockParams =
                                (FrameLayout.LayoutParams) rawDockParams;
                        dockParams.bottomMargin = bottomInset;
                        dockParams.height = dp(dockHeightDp() + compactHomeDockBottomMarginDp());
                        qaDiagnostics.countLayoutMutation("insets", "compact_dock_layout");
                        compactDockSlot.setLayoutParams(dockParams);
                    }
                }
                if (favoriteDockLayout != null && favoriteDock != null) {
                    favoriteDockLayout.bottomMargin = dp(compactHomeDockBottomMarginDp());
                    qaDiagnostics.countLayoutMutation("insets", "favorite_dock_layout");
                    favoriteDock.setLayoutParams(favoriteDockLayout);
                }
                qaDiagnostics.countLayoutMutation("insets", "compact_grid_padding");
                appsGrid.setPadding(dp(24), dp(compactHomeGridEdgePaddingTopDp()),
                        dp(24), dp(compactHomeGridEdgePaddingBottomDp()));
            } else {
                qaDiagnostics.countLayoutMutation("insets", "grid_padding");
                appsGrid.setPadding(dp(24) + leftInset,
                        dp(homeGridTopPaddingDp()) + wallpaperInsetTop,
                        dp(24) + rightInset, dp(24));
                if (favoriteDockLayout != null && favoriteDock != null) {
                    favoriteDockLayout.bottomMargin = dp(dockBottomMarginDp()) + bottomInset;
                    qaDiagnostics.countLayoutMutation("insets", "favorite_dock_layout");
                    favoriteDock.setLayoutParams(favoriteDockLayout);
                }
                if (searchPillLayout != null && searchPill != null) {
                    searchPillLayout.bottomMargin = dp(104) + bottomInset;
                    qaDiagnostics.countLayoutMutation("insets", "search_pill_layout");
                    searchPill.setLayoutParams(searchPillLayout);
                }
            }
            imeBottomInset = imeBottomInset(insets);
            if (searchOverlayLayout != null && searchOverlay != null) {
                // With edge-to-edge guests, the IME may not resize the
                // decor. Lift the whole drawer above the keyboard when an
                // IME inset is reported; subtracting the navigation inset
                // avoids applying the same safe area twice.
                int drawerBottom = Math.max(0, imeBottomInset - bottomInset);
                searchOverlayLayout.bottomMargin = drawerBottom;
                qaDiagnostics.countLayoutMutation("insets", "search_overlay_layout");
                searchOverlay.setLayoutParams(searchOverlayLayout);
                searchOverlay.post(this::refreshDrawerChrome);
            }
            refreshAdaptiveColumns(root);
            refreshGridProtection(root);
            return insets;
        });
        refreshFrostedChrome();
        return root;
    }

    /**
     * Builds the overflow Home as three independent native regions: a fixed
     * Search slot below the status-bar safe area, a scrollable complete
     * adaptive grid (five columns normally, three or four when narrow), and a
     * fixed Home-only dock above the bottom inset.
     * Large accessibility fonts therefore scroll only the content that needs
     * more room; Search and the dock remain usable at all times.
     */
    private void buildCompactHomeScroll(FrameLayout root) {
        compactHomeScroll = new HomeScrollView(this);
        compactHomeScroll.setFillViewport(true);
        // The scroll viewport receives its top and bottom margins from the
        // measured Search/dock slots below. Clipping keeps a grid row from
        // painting into either fixed control region.
        compactHomeScroll.setClipToPadding(true);
        compactHomeScroll.setVerticalScrollBarEnabled(false);
        compactHomeScroll.setOverScrollMode(View.OVER_SCROLL_IF_CONTENT_SCROLLS);
        compactHomeScroll.setFocusable(false);
        compactHomeScroll.setPadding(0, 0, 0, 0);
        compactHomeScroll.setOnScrollChangeListener((view, scrollX, scrollY,
                oldScrollX, oldScrollY) -> {
            if (frostedSearchPill != null) {
                frostedSearchPill.invalidate();
            }
            if (frostedFavoriteDock != null) {
                frostedFavoriteDock.invalidate();
            }
        });

        compactHomeContent = new LinearLayout(this);
        compactHomeContent.setOrientation(LinearLayout.VERTICAL);
        compactHomeContent.setGravity(Gravity.CENTER_HORIZONTAL);
        compactHomeContent.setPadding(0, 0, 0, dp(compactHomeScrollBottomPaddingDp()));

        compactSearchSlot = new FrameLayout(this);
        compactSearchSlot.setClipChildren(false);
        compactSearchSlot.addView(frostedSearchPill, frostedPlaceholderLayout());
        compactSearchSlot.addView(searchPill, searchPillLayout);

        compactGridLayout = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, compactHomeGridHeightPx());
        compactHomeContent.addView(appsGrid, compactGridLayout);

        // Keep the dock out of the scrolled flow. Its slot is still a real
        // FrameLayout so the frosted surface and the native dock buttons
        // share exact bounds, but the slot itself is anchored to the Home
        // viewport's bottom safe area.
        compactDockSlot = new FrameLayout(this);
        compactDockSlot.setClipChildren(false);
        compactDockSlot.addView(frostedFavoriteDock, frostedPlaceholderLayout());
        compactDockSlot.addView(favoriteDock, favoriteDockLayout);

        compactHomeScroll.addView(compactHomeContent, new ScrollView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        FrameLayout.LayoutParams scrollParams = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT,
                Gravity.TOP | Gravity.START);
        scrollParams.topMargin = dp(statusBarInsetEstimateDp()
                + compactHomeSearchTopMarginDp()
                + compactHomeSearchMinHeightDp()
                + compactHomeFlowGapDp());
        scrollParams.bottomMargin = dp(dockHeightDp() + compactHomeDockBottomMarginDp());
        root.addView(compactHomeScroll, scrollParams);
        FrameLayout.LayoutParams searchSlotParams = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.START);
        searchSlotParams.topMargin = dp(statusBarInsetEstimateDp());
        root.addView(compactSearchSlot, searchSlotParams);
        FrameLayout.LayoutParams dockSlotParams = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                dp(dockHeightDp() + compactHomeDockBottomMarginDp()),
                Gravity.BOTTOM | Gravity.START);
        root.addView(compactDockSlot, dockSlotParams);
        bindFrostedToControl(searchPill, frostedSearchPill);
        bindFrostedToControl(favoriteDock, frostedFavoriteDock);
    }

    /**
     * Returns true for the ultra-compact logical viewport so Search, the
     * scrollable grid, and the fixed dock use the adaptive three-region
     * composition even when the normal-font minimum happens to fit. Larger
     * text metrics then add only their actual grid overflow. The estimate
     * includes the platform status-bar space and measured scaled label line
     * box; it never changes density or font scale.
     */
    private boolean compactHomeUsesScrollContent() {
        float heightDp = currentWindowHeightDp();
        if (heightDp <= 0f || heightDp >= 360f) {
            return false;
        }
        float density = getResources().getDisplayMetrics().density;
        if (density <= 0f) {
            return false;
        }
        float rowHeightDp = measuredLauncherTileHeightPx() / density;
        float requiredDp = statusBarInsetEstimateDp()
                + compactHomeSearchTopMarginDp()
                + compactHomeSearchMinHeightDp()
                + compactHomeFlowGapDp()
                + compactHomeGridEdgePaddingTopDp()
                + rowHeightDp
                + compactHomeGridEdgePaddingBottomDp()
                + dockHeightDp()
                + compactHomeDockBottomMarginDp()
                + compactHomeContentBottomPaddingDp();
        return ultraCompactLauncher() || heightDp <= requiredDp;
    }

    private int statusBarInsetEstimateDp() {
        int resourceId = getResources().getIdentifier(
                "status_bar_height", "dimen", "android");
        if (resourceId != 0) {
            try {
                float density = getResources().getDisplayMetrics().density;
                if (density > 0f) {
                    return Math.max(0, Math.round(
                            getResources().getDimension(resourceId) / density));
                }
            } catch (RuntimeException ignored) {
                // Use the platform's conventional compact status-bar estimate.
            }
        }
        return 24;
    }

    /**
     * Measures the same two-line label contract used by AppsAdapter. TextView
     * remains the authority for the actual glyph metrics and wrapping; this
     * value is used by both the row budget and the adaptive icon calculation.
     */
    private int measuredLauncherLabelHeightPx() {
        return measuredLauncherLabelHeightPx(appsGrid);
    }

    /**
     * Measures the reference label at the column count that the same grid
     * will actually use.  The old implementation always divided by five,
     * which understated the row height as soon as an accessibility layout
     * adapted to four or three columns.
     */
    private int measuredLauncherLabelHeightPx(GridView grid) {
        int availableWidth = gridAvailableWidthPx(grid);
        int columns = adaptiveColumnsForAvailableWidth(availableWidth,
                HOME_GRID_COLUMNS);
        int columnWidth = Math.max(dp(MINIMUM_TILE_TARGET_DP),
                (availableWidth - dp(8) * Math.max(0, columns - 1)) / Math.max(1, columns));
        int horizontalPadding = dp(ultraCompactLauncher() ? 2 : 4);
        int labelWidth = Math.max(dp(MINIMUM_TILE_TARGET_DP),
                columnWidth - horizontalPadding * 2);
        // Settings is localized and stable. Play Store is the fixed product
        // caption with the most representative word boundary in the default
        // Home, so a two-line result remains in the row budget as well.
        return Math.max(
                measureLauncherLabelHeightPx(localizedSettingsCaption(), labelWidth),
                measureLauncherLabelHeightPx("Play Store", labelWidth));
    }

    private int measureLauncherLabelHeightPx(String caption, int labelWidth) {
        TextView sample = label(caption, labelTextSizeSp(), onSurfaceColor);
        sample.setIncludeFontPadding(true);
        sample.setMaxLines(LAUNCHER_LABEL_MAX_LINES);
        sample.setEllipsize(android.text.TextUtils.TruncateAt.END);
        sample.setBreakStrategy(Layout.BREAK_STRATEGY_HIGH_QUALITY);
        sample.setHyphenationFrequency(Layout.HYPHENATION_FREQUENCY_NONE);
        sample.measure(
                View.MeasureSpec.makeMeasureSpec(labelWidth, View.MeasureSpec.AT_MOST),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED));
        return sample.getMeasuredHeight();
    }

    /**
     * Measures one stable, localized system caption for the column policy.
     * Installed third-party labels are intentionally excluded: adding a long
     * app name must not make the whole launcher reflow unpredictably.
     */
    private int measuredLauncherReferenceLabelWidthPx() {
        return Math.max(
                measureLauncherReferenceWidthPx(localizedSettingsCaption()),
                measureLauncherReferenceWidthPx("Play Store"));
    }

    private int measureLauncherReferenceWidthPx(String caption) {
        TextView sample = label(caption, labelTextSizeSp(), onSurfaceColor);
        sample.setIncludeFontPadding(true);
        sample.setSingleLine(true);
        sample.setMaxLines(1);
        sample.setEllipsize(null);
        sample.setBreakStrategy(Layout.BREAK_STRATEGY_HIGH_QUALITY);
        sample.setHyphenationFrequency(Layout.HYPHENATION_FREQUENCY_NONE);
        sample.measure(
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED));
        return Math.max(0, sample.getMeasuredWidth());
    }

    private String localizedSettingsCaption() {
        for (AppEntry app : allApps) {
            if (app.productIconKind == ICON_SETTINGS && app.label != null
                    && app.label.trim().length() > 0) {
                return app.label;
            }
        }
        // Android's Settings label is localized by the system package when it
        // is available. This stable fallback keeps the policy deterministic
        // during the first pre-PackageManager layout pass.
        return "Settings";
    }

    private int gridAvailableWidthPx(GridView grid) {
        if (grid != null && grid.getWidth() > 0) {
            return Math.max(0, grid.getWidth()
                    - grid.getPaddingLeft() - grid.getPaddingRight());
        }
        float density = getResources().getDisplayMetrics().density;
        int widthPx = density > 0f
                ? Math.round(currentWindowWidthDp() * density)
                : dp(400);
        return Math.max(0, widthPx - dp(48));
    }

    private int adaptiveColumnsForAvailableWidth(int availableWidth, int maximumColumns) {
        int labelPadding = dp(ultraCompactLauncher() ? 2 : 4);
        int measuredLabelWidth = measuredLauncherReferenceLabelWidthPx();
        int readableCellCap = GuestHomeBudget.fontAwareReadableCellWidthCapPx(
                availableWidth,
                maximumColumns,
                dp(8),
                minimumTileWidthPx(),
                getResources().getConfiguration().fontScale);
        int columns = GuestHomeBudget.adaptiveColumnCount(
                availableWidth,
                maximumColumns,
                dp(8),
                minimumTileWidthPx(),
                measuredLabelWidth,
                labelPadding,
                readableCellCap);
        // A small Home can keep four visible tiles in one row only when the
        // complete measured reference cell fits four columns. The target
        // width alone is insufficient at a large accessibility scale: keep
        // the readable three-column result and let the enclosing Home scroll
        // expose the second row when the label needs it.
        if (compactHomeScrollable && ultraCompactLauncher()
                && getResources().getConfiguration().fontScale >= 1.5f) {
            int readableCellWidth = GuestHomeBudget.boundedReadableCellWidthPx(
                    measuredLabelWidth,
                    labelPadding,
                    minimumTileWidthPx(),
                    Integer.MAX_VALUE);
            columns = GuestHomeBudget.compactSingleRowColumnCount(
                    visibleApps.size(), columns, Math.min(maximumColumns, 4),
                    availableWidth, dp(8), minimumTileWidthPx(), readableCellWidth);
        }
        return columns;
    }

    /**
     * Measures one complete compact tile using the current visual glyph size.
     * The ultra-compact path deliberately has a 48dp minimum for the hit
     * target, while the regular layouts preserve their established minimum
     * tile rhythm.
     */
    private int measuredLauncherTileHeightPx() {
        return measuredLauncherTileHeightPx(appsGrid);
    }

    private int measuredLauncherTileHeightPx(GridView grid) {
        int labelHeight = measuredLauncherLabelHeightPx(grid);
        int verticalPadding = dp(ultraCompactLauncher() ? 1 : 3) * 2;
        int labelTopMargin = dp(ultraCompactLauncher() ? 1 : 3);
        int measured = dp(launcherIconDp()) + labelTopMargin
                + labelHeight + verticalPadding;
        int minimum = ultraCompactLauncher()
                ? dp(48) : dp(launcherTileHeightDp());
        return Math.max(minimum, measured);
    }

    /**
     * Chooses an icon size from the measured compact viewport. Search and the
     * Home-only dock are already outside this viewport, so the remaining
     * height is the real budget for one complete adaptive tile row. The
     * visual glyph can shrink to 24dp, but its LinearLayout cell remains a
     * native 48dp-or-larger target.
     */
    private void refreshCompactIconBudget() {
        if (!compactHomeScrollable || !ultraCompactLauncher()) {
            return;
        }
        float density = getResources().getDisplayMetrics().density;
        if (density <= 0f) {
            return;
        }
        int viewportPx = compactHomeScroll == null ? 0 : compactHomeScroll.getHeight();
        int viewportDp;
        if (viewportPx > 0) {
            viewportDp = Math.max(1, (int) Math.ceil(viewportPx / density));
        } else {
            // Before the first layout pass, use the same fixed-slot estimate
            // that decides whether compact Home is needed. The real measured
            // viewport replaces this value on the next global-layout pass.
            viewportDp = Math.max(1, Math.round(currentWindowHeightDp())
                    - statusBarInsetEstimateDp()
                    - compactHomeSearchTopMarginDp()
                    - compactHomeSearchMinHeightDp()
                    - compactHomeFlowGapDp()
                    - dockHeightDp()
                    - compactHomeDockBottomMarginDp());
        }
        int labelHeightDp = Math.max(1, (int) Math.ceil(
                measuredLauncherLabelHeightPx() / density));
        int gridTopDp = appsGrid == null
                ? compactHomeGridEdgePaddingTopDp()
                : Math.max(0, (int) Math.ceil(appsGrid.getPaddingTop() / density));
        int gridBottomDp = appsGrid == null
                ? compactHomeGridEdgePaddingBottomDp()
                : Math.max(0, (int) Math.ceil(appsGrid.getPaddingBottom() / density));
        int labelTopDp = ultraCompactLauncher() ? 1 : 3;
        int tileVerticalPaddingDp = ultraCompactLauncher() ? 2 : 6;
        int desired = GuestHomeBudget.visualIconDpForViewport(
                viewportDp,
                gridTopDp,
                gridBottomDp,
                labelHeightDp,
                labelTopDp,
                tileVerticalPaddingDp,
                40,
                24);
        if (adaptiveCompactIconDp == desired) {
            return;
        }
        adaptiveCompactIconDp = desired;
        if (appsAdapter != null) {
            // Rebind the actual ImageView and tile minimum height. The next
            // layout pass then recomputes the full row from the same measured
            // TextView metrics, rather than assuming the old 40dp glyph.
            appsAdapter.notifyDataSetChanged();
        }
        if (appsGrid != null) {
            lastCompactGridHeight = -1;
            qaDiagnostics.countLayoutMutation("compact", "grid_request_layout");
            appsGrid.requestLayout();
            appsGrid.post(this::refreshCompactHomeGridHeight);
        }
    }

    private int compactHomeGridHeightPx() {
        int columns = appsGrid == null
                ? HOME_GRID_COLUMNS : Math.max(1, appsGrid.getNumColumns());
        int rows = Math.max(1, (visibleApps.size() + columns - 1) / columns);
        int rowHeight = measuredLauncherTileHeightPx();
        if (appsGrid != null) {
            for (int index = 0; index < appsGrid.getChildCount(); index++) {
                View child = appsGrid.getChildAt(index);
                if (child != null) {
                    rowHeight = Math.max(rowHeight, child.getHeight());
                }
            }
        }
        int spacing = dp(ultraCompactLauncher() ? 8 : 16);
        int top = appsGrid == null ? dp(homeGridTopPaddingDp())
                : appsGrid.getPaddingTop();
        int bottom = appsGrid == null ? dp(24) : appsGrid.getPaddingBottom();
        return top + rows * rowHeight + Math.max(0, rows - 1) * spacing + bottom;
    }

    private void refreshCompactHomeGridHeight() {
        if (!compactHomeScrollable || compactGridLayout == null || appsGrid == null) {
            return;
        }
        int height = compactHomeGridHeightPx();
        if (height == lastCompactGridHeight) {
            return;
        }
        lastCompactGridHeight = height;
        compactGridLayout.height = height;
        qaDiagnostics.countLayoutMutation("compact", "grid_layout_params");
        appsGrid.setLayoutParams(compactGridLayout);
        refreshCompactHomeContentHeight();
    }

    /**
     * Keep the compact grid's minimum height explicit from its measured rows.
     * The bottom padding reserves the fixed Home dock area, so the outer
     * ScrollView can expose every scaled label row without letting the grid
     * run underneath the dock.
     */
    private void refreshCompactHomeContentHeight() {
        if (!compactHomeScrollable || compactHomeContent == null) {
            return;
        }
        int gridHeight = compactGridLayout == null
                ? compactHomeGridHeightPx() : Math.max(0, compactGridLayout.height);
        int bottomPadding = dp(compactHomeScrollBottomPaddingDp());
        if (compactHomeContent.getPaddingBottom() != bottomPadding) {
            qaDiagnostics.countLayoutMutation("compact", "content_padding");
            compactHomeContent.setPadding(compactHomeContent.getPaddingLeft(),
                    compactHomeContent.getPaddingTop(),
                    compactHomeContent.getPaddingRight(), bottomPadding);
        }
        int requiredHeight = gridHeight + bottomPadding;
        if (compactHomeContent.getMinimumHeight() != requiredHeight) {
            qaDiagnostics.countLayoutMutation("compact", "content_min_height");
            compactHomeContent.setMinimumHeight(requiredHeight);
        }

        // The fixed slots define the scroll viewport. Use measured Search
        // height so a large native font expands the gap without clipping the
        // first row; keep a minimum for the initial pre-layout pass.
        int searchHeight = compactSearchSlot == null
                ? dp(compactHomeSearchTopMarginDp() + compactHomeSearchMinHeightDp())
                : Math.max(compactSearchSlot.getMeasuredHeight(),
                        dp(compactHomeSearchTopMarginDp() + compactHomeSearchMinHeightDp()));
        int topInset = Math.max(wallpaperInsetTop, dp(statusBarInsetEstimateDp()));
        int scrollTop = topInset + searchHeight + dp(compactHomeFlowGapDp());
        int scrollBottom = systemBottomInset
                + dp(dockHeightDp() + compactHomeDockBottomMarginDp());
        if (compactHomeScroll != null) {
            ViewGroup.LayoutParams rawScrollParams = compactHomeScroll.getLayoutParams();
            if (rawScrollParams instanceof FrameLayout.LayoutParams) {
                FrameLayout.LayoutParams scrollParams =
                        (FrameLayout.LayoutParams) rawScrollParams;
                if (scrollParams.topMargin != scrollTop
                        || scrollParams.bottomMargin != scrollBottom) {
                    scrollParams.topMargin = scrollTop;
                    scrollParams.bottomMargin = scrollBottom;
                    qaDiagnostics.countLayoutMutation("compact", "scroll_layout_params");
                    compactHomeScroll.setLayoutParams(scrollParams);
                }
            }
        }
    }

    /**
     * The display may be a 300dp-high landscape guest, a 600dp-high guest, or
     * have a user font scale above 1.0. Derive the protected grid tail from
     * the actual dock/search positions instead of assuming one screen size.
     */
    private void refreshGridProtection(View root) {
        if (compactHomeScrollable || appsGrid == null || root == null || root.getHeight() <= 0) {
            return;
        }
        int rootHeight = root.getHeight();
        int firstProtectedTop = rootHeight;
        boolean fixedHomeControlVisible = false;
        if (searchPill != null && searchPill.getVisibility() == View.VISIBLE
                && searchPill.getHeight() > 0) {
            firstProtectedTop = Math.min(firstProtectedTop, Math.max(0, searchPill.getTop()));
            fixedHomeControlVisible = true;
        }
        if (favoriteDock != null && favoriteDock.getVisibility() == View.VISIBLE
                && favoriteDock.getHeight() > 0) {
            firstProtectedTop = Math.min(firstProtectedTop, Math.max(0, favoriteDock.getTop()));
            fixedHomeControlVisible = true;
        }
        int safety = dp(ultraCompactLauncher() ? 6 : (compactLauncher() ? 10 : 14));
        int protectedBottom = fixedHomeControlVisible
                ? Math.max(0, firstProtectedTop - safety)
                : rootHeight;
        int desiredBottomMargin = fixedHomeControlVisible
                ? Math.max(0, rootHeight - protectedBottom)
                : 0;

        // Keep this bound strict for the regular fixed-control composition. A
        // previous minimum-height clamp could make the grid extend underneath
        // fixed controls on an exceptionally short guest. The compact flow
        // returns above and gives the complete grid to its outer ScrollView;
        // here a partial row is preferable to overlap because GridView can
        // scroll it when the viewport grows.
        int bottomMargin = desiredBottomMargin;
        int gridHeight = Math.max(0, rootHeight - bottomMargin);
        int topPadding = Math.min(gridBaseTopPadding,
                Math.max(0, gridHeight - dp(1)));

        // Keep only a small tail inside the clipped viewport. The large
        // historical padding value made the effective content region vanish
        // at high font scales and did not protect against child drawing when
        // clipToPadding was disabled.
        int desiredTail = Math.max(dp(ultraCompactLauncher() ? 12
                        : (compactLauncher() ? 20 : 28)),
                systemBottomInset + dp(8));
        int maximumTail = Math.max(0, gridHeight - topPadding - dp(48));
        int bottomPadding = Math.min(desiredTail, maximumTail);

        boolean changed = bottomPadding != lastGridBottomPadding
                || bottomMargin != lastGridBottomMargin;
        if (!changed) {
            return;
        }
        lastGridBottomPadding = bottomPadding;
        lastGridBottomMargin = bottomMargin;
        int[] current = new int[4];
        current[0] = appsGrid.getPaddingLeft();
        current[1] = topPadding;
        current[2] = appsGrid.getPaddingRight();
        appsGrid.setPadding(current[0], current[1], current[2], bottomPadding);
        if (appsGridLayout != null) {
            appsGridLayout.bottomMargin = bottomMargin;
            appsGrid.setLayoutParams(appsGridLayout);
        }
    }

    private int[] safeContentInsets(WindowInsets insets) {
        if (Build.VERSION.SDK_INT >= 30) {
            android.graphics.Insets safe = insets.getInsets(
                    WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
            return new int[] {safe.left, safe.top, safe.right, safe.bottom};
        }
        return new int[] {
                insets.getSystemWindowInsetLeft(),
                insets.getSystemWindowInsetTop(),
                insets.getSystemWindowInsetRight(),
                insets.getSystemWindowInsetBottom()
        };
    }

    private void refreshAdaptiveColumns(View root) {
        if (root == null) {
            return;
        }
        adaptGridColumns(appsGrid, HOME_GRID_COLUMNS);
        adaptGridColumns(drawerGrid, HOME_GRID_COLUMNS);
    }

    /**
     * Five columns is the product default. Reduce the count when the actual
     * inset-adjusted viewport cannot give the stable localized Settings
     * reference caption a bounded readable cell. The 48dp target remains a
     * hard floor, and the helper retains three target-sized columns whenever
     * that is physically possible. The full app name remains available
     * through the tile's content description; the longest installed label is
     * never allowed to reflow the whole launcher.
     *
     * The calculation uses the laid-out window rather than physical display
     * metrics, so a resizable guest and RTL window follow the same target-size
     * rule. GridView keeps native keyboard focus traversal for the resulting
     * rows.
     */
    private void adaptGridColumns(GridView grid, int maximumColumns) {
        if (grid == null || grid.getWidth() <= 0) {
            return;
        }
        int availableWidth = Math.max(0,
                grid.getWidth() - grid.getPaddingLeft() - grid.getPaddingRight());
        int columns = adaptiveColumnsForAvailableWidth(availableWidth, maximumColumns);
        if (grid.getNumColumns() != columns) {
            qaDiagnostics.countLayoutMutation(
                    grid == drawerGrid ? "drawer_grid" : "home_grid", "column_count");
            grid.setNumColumns(columns);
        }
    }

    private int minimumTileWidthPx() {
        // The accessibility target is independent from the readable caption
        // reference used by adaptiveColumnsForAvailableWidth().
        return dp(MINIMUM_TILE_TARGET_DP);
    }

    private int imeBottomInset(WindowInsets insets) {
        if (Build.VERSION.SDK_INT < 30 || insets == null) {
            return 0;
        }
        try {
            return insets.getInsets(WindowInsets.Type.ime()).bottom;
        } catch (RuntimeException ignored) {
            return 0;
        }
    }

    private Drawable loadWallpaper() {
        WallpaperManager manager = WallpaperManager.getInstance(this);
        try {
            Drawable wallpaper = manager.getDrawable();
            if (wallpaper != null) {
                return wallpaper;
            }
        } catch (SecurityException denied) {
            // Android 16 restricts the current-wallpaper read. The managed
            // HOME is platform-signed and declares READ_WALLPAPER_INTERNAL;
            // if an older image still denies it, use its framework default
            // rather than requesting broad storage access or going black.
            try {
                Drawable builtIn = manager.getBuiltInDrawable();
                if (builtIn != null) {
                    return builtIn;
                }
            } catch (RuntimeException ignored) {
                // Continue to the neutral surface below.
            }
        } catch (RuntimeException ignored) {
            // A headless or restricted guest may not expose WallpaperManager.
            try {
                Drawable builtIn = manager.getBuiltInDrawable();
                if (builtIn != null) {
                    return builtIn;
                }
            } catch (RuntimeException ignoredBuiltIn) {
                // Continue to the neutral surface below.
            }
        }
        return null;
    }

    private View buildSearchPill() {
        LinearLayout pill = new LinearLayout(this);
        pill.setOrientation(LinearLayout.HORIZONTAL);
        pill.setGravity(Gravity.CENTER);
        boolean iconOnly = compactSearchIconOnly();
        // Keep the search affordance compact on a 400dp-wide guest. The
        // 48dp minimum height remains the touch/accessibility contract; at a
        // large accessibility scale the compact header uses the icon-only
        // form so a scaled caption cannot consume the first grid row.
        pill.setPaddingRelative(dp(iconOnly ? 0 : 12), 0, dp(iconOnly ? 0 : 14), 0);
        pill.setMinimumWidth(dp(iconOnly ? 48 : 144));
        pill.setMinimumHeight(dp(48));
        pill.setBackground(interactiveBackground(
                withAlpha(surfaceContainerHighColor, surfaceAlpha(176)),
                withAlpha(accentColor, darkTheme ? 190 : 42),
                withAlpha(accentColor, 110), dp(homeSurfaceRadiusDp())));
        pill.setElevation(dp(4));
        pill.setFocusable(true);
        // The close path restores Search focus after the IME has dismissed;
        // touch-mode focus is required for that request to succeed reliably.
        pill.setFocusableInTouchMode(true);
        pill.setClickable(true);
        pill.setContentDescription("Search apps");

        ImageView icon = new ImageView(this);
        // Launcher-owned glyphs use the pinned Phosphor Regular vector set. The
        // Android framework supplies the tint; this keeps the same weight and
        // optical bounds in the HOME pill, drawer, and compact dock.
        Drawable searchIcon = phosphorRegularIcon("magnifying_glass", accentColor);
        icon.setImageDrawable(searchIcon);
        icon.setScaleType(ImageView.ScaleType.CENTER_INSIDE);
        pill.addView(icon, new LinearLayout.LayoutParams(dp(24), dp(24)));

        if (!iconOnly) {
            TextView title = label("Search", 14, onSurfaceColor);
            title.setGravity(Gravity.CENTER_VERTICAL);
            title.setIncludeFontPadding(false);
            title.setSingleLine(true);
            title.setBreakStrategy(Layout.BREAK_STRATEGY_HIGH_QUALITY);
            title.setHyphenationFrequency(Layout.HYPHENATION_FREQUENCY_NONE);
            // Keep the native SP line metrics intact at normal accessibility
            // scale. The pill uses WRAP_CONTENT with a 48dp minimum, so the
            // measured title cannot be clipped by a fixed placement surface.
            title.setMinHeight(dp(48));
            LinearLayout.LayoutParams titleParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT);
            titleParams.setMarginStart(dp(8));
            pill.addView(title, titleParams);
        } else {
            // At a 400 x 225dp logical workspace with a large accessibility
            // font, the text label becomes the dominant top row. Keep the
            // native 48dp target and expose the full action through the
            // content description and tooltip in the compact header.
            pill.setTooltipText("Search apps");
        }
        // Take touch-mode focus before View.onTouchEvent runs.  Its native
        // ACTION_UP state machine then sees an already-focused view and keeps
        // the first tap eligible for performClick().  Returning false leaves
        // click, cancellation, and long-press handling entirely native.
        pill.setOnTouchListener((view, event) -> {
            if (event.getActionMasked() == android.view.MotionEvent.ACTION_DOWN
                    && view.isFocusableInTouchMode()
                    && !view.hasFocus()) {
                view.requestFocus();
            }
            return false;
        });
        pill.setOnClickListener(view -> openSearchOverlay());
        return pill;
    }

    private View buildSearchOverlay() {
        searchOverlay = new FrameLayout(this);
        searchOverlay.setVisibility(View.GONE);
        searchOverlay.setBackgroundColor(withAlpha(Color.BLACK, darkTheme ? 76 : 44));
        searchOverlay.setClickable(true);
        searchOverlay.setFocusable(true);
        searchOverlay.setContentDescription("App drawer");

        drawerPanel = new FrameLayout(this);
        // The drawer itself is a readable result surface. Keep the wallpaper
        // and scrim visible around it, but do not let the Home grid show
        // through the panel behind a filtered result.
        drawerPanel.setBackground(roundRect(
                withAlpha(surfaceColor, 255), dp(homeSurfaceRadiusDp())));
        drawerPanel.setElevation(dp(8));
        drawerPanel.setPadding(dp(16), dp(14), dp(16), dp(12));
        FrameLayout.LayoutParams panelParams = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT);
        panelParams.setMarginStart(dp(10));
        panelParams.setMarginEnd(dp(10));
        panelParams.topMargin = dp(62);
        panelParams.bottomMargin = dp(10);
        searchOverlay.addView(drawerPanel, panelParams);

        LinearLayout drawerContent = new LinearLayout(this);
        drawerContent.setOrientation(LinearLayout.VERTICAL);
        drawerPanel.addView(drawerContent, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        drawerHeader = new LinearLayout(this);
        drawerHeader.setGravity(Gravity.CENTER_VERTICAL);
        drawerTitle = label("All apps", 22, onSurfaceColor);
        drawerTitle.setTypeface(android.graphics.Typeface.DEFAULT, android.graphics.Typeface.BOLD);
        drawerTitle.setIncludeFontPadding(false);
        drawerTitle.setMinHeight(dp(48));
        drawerHeader.addView(drawerTitle, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        drawerHeaderClose = buildDrawerCloseButton();
        drawerHeader.addView(drawerHeaderClose, new LinearLayout.LayoutParams(dp(48), dp(48)));
        drawerContent.addView(drawerHeader);

        drawerCompactClose = buildDrawerCloseButton();
        drawerCompactClose.setVisibility(View.GONE);

        LinearLayout searchRow = new LinearLayout(this);
        searchRow.setGravity(Gravity.CENTER_VERTICAL);
        searchRow.setPaddingRelative(dp(14), 0, dp(6), 0);
        searchRow.setBackground(interactiveBackground(
                withAlpha(surfaceContainerColor, surfaceAlpha(246)),
                withAlpha(surfaceContainerHighColor, surfaceAlpha(246)),
                withAlpha(accentColor, 100), dp(homeSurfaceRadiusDp())));
        drawerSearchRow = searchRow;
        ImageView icon = new ImageView(this);
        Drawable searchIcon = phosphorRegularIcon("magnifying_glass", onSurfaceVariantColor);
        icon.setImageDrawable(searchIcon);
        searchRow.addView(icon, new LinearLayout.LayoutParams(dp(24), dp(24)));

        searchField = new EditText(this);
        searchField.setSingleLine(true);
        searchField.setTextColor(onSurfaceColor);
        searchField.setHintTextColor(withAlpha(onSurfaceVariantColor, 210));
        searchField.setTextSize(15);
        searchField.setHint("Search apps");
        // Keep the drawer visible in landscape even at large font scales.
        // The default extract editor replaces the small guest window with a
        // fullscreen IME surface, hiding the app results and close action.
        // This is the native editor contract for an in-context launcher
        // search, rather than a custom keyboard workaround.
        searchField.setImeOptions(EditorInfo.IME_ACTION_SEARCH
                | EditorInfo.IME_FLAG_NO_EXTRACT_UI
                | EditorInfo.IME_FLAG_NO_FULLSCREEN);
        searchField.setInputType(InputType.TYPE_CLASS_TEXT
                | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        searchField.setBackgroundColor(Color.TRANSPARENT);
        searchField.setPaddingRelative(dp(10), 0, 0, 0);
        searchField.setMinHeight(dp(48));
        searchField.setContentDescription("Search apps");
        searchRow.addView(searchField, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        clearSearchButton = new ImageButton(this);
        Drawable clearIcon = phosphorRegularIcon("x", onSurfaceVariantColor);
        clearSearchButton.setImageDrawable(clearIcon);
        clearSearchButton.setScaleType(ImageView.ScaleType.CENTER_INSIDE);
        clearSearchButton.setPadding(dp(12), dp(12), dp(12), dp(12));
        clearSearchButton.setContentDescription("Clear search");
        clearSearchButton.setFocusable(true);
        clearSearchButton.setClickable(true);
        clearSearchButton.setVisibility(View.GONE);
        clearSearchButton.setBackground(interactiveBackground(
                Color.TRANSPARENT, withAlpha(accentColor, 34),
                withAlpha(accentColor, 90), dp(homeControlRadiusDp())));
        clearSearchButton.setOnClickListener(view -> searchField.setText(""));
        // The clear action is a real keyboard-focus target, not only an icon
        // painted inside the text field. Keep all its dimensions >=48dp.
        searchRow.addView(clearSearchButton, new LinearLayout.LayoutParams(dp(48), dp(48)));
        // When the drawer has very little vertical room, the close action
        // joins this same row so removing the title never removes a 48dp
        // keyboard/touch target.
        searchRow.addView(drawerCompactClose, new LinearLayout.LayoutParams(dp(48), dp(48)));
        drawerContent.addView(searchRow, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(52)));

        refreshDrawerChrome();

        /*
         * The drawer grid lives below the search row. It remains a native
         * scroll view even when an IME inset reduces the available height.
         */
        drawerGrid = new GridView(this);
        drawerGrid.setNumColumns(HOME_GRID_COLUMNS);
        drawerGrid.setColumnWidth(dp(48));
        drawerGrid.setStretchMode(GridView.STRETCH_COLUMN_WIDTH);
        drawerGrid.setHorizontalSpacing(dp(8));
        drawerGrid.setVerticalSpacing(dp(12));
        int drawerGridTopPadding = ultraCompactLauncher() ? 4 : 18;
        int drawerGridBottomPadding = ultraCompactLauncher() ? 4 : 12;
        drawerGrid.setPadding(dp(4), dp(drawerGridTopPadding),
                dp(4), dp(drawerGridBottomPadding));
        drawerGrid.setClipToPadding(true);
        drawerGrid.setClipChildren(true);
        drawerGrid.setSelector(android.R.color.transparent);
        drawerGrid.setVerticalScrollBarEnabled(false);
        drawerGrid.setFocusable(true);
        drawerGrid.setAdapter(appsAdapter);
        drawerContent.addView(drawerGrid, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));

        drawerEmptyState = label("No matching apps", 15, onSurfaceVariantColor);
        drawerEmptyState.setGravity(Gravity.CENTER);
        drawerEmptyState.setPadding(dp(16), dp(8), dp(16), dp(8));
        drawerEmptyState.setVisibility(View.GONE);
        drawerPanel.addView(drawerEmptyState, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER));

        searchOverlay.setOnClickListener(view -> closeSearchOverlay());
        drawerPanel.setOnClickListener(view -> { /* keep taps inside the drawer */ });
        // The panel only consumes taps so an outside-scrim click cannot be
        // mistaken for a drawer action. It is not itself an action target:
        // keeping it focusable creates a large unnamed node in the native
        // accessibility tree and can strand keyboard/DPAD focus between the
        // labelled search, close, clear, and app controls. `NO` excludes this
        // container while leaving its accessible children discoverable.
        drawerPanel.setFocusable(false);
        drawerPanel.setFocusableInTouchMode(false);
        drawerPanel.setImportantForAccessibility(
                View.IMPORTANT_FOR_ACCESSIBILITY_NO);

        searchField.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence s, int start, int count, int after) { }

            @Override
            public void onTextChanged(CharSequence s, int start, int before, int count) {
                boolean hasText = s != null && s.length() > 0;
                clearSearchButton.setVisibility(hasText ? View.VISIBLE : View.GONE);
                filterApps(s == null ? "" : s.toString());
            }

            @Override
            public void afterTextChanged(Editable s) { }
        });
        searchField.setOnEditorActionListener((view, actionId, event) -> {
            if (actionId == EditorInfo.IME_ACTION_SEARCH
                    || (event != null && event.getKeyCode() == KeyEvent.KEYCODE_ENTER)) {
                hideKeyboard(view);
                view.clearFocus();
                return true;
            }
            return false;
        });
        return searchOverlay;
    }

    private ImageButton buildDrawerCloseButton() {
        ImageButton closeButton = new ImageButton(this);
        Drawable closeIcon = phosphorRegularIcon("x", onSurfaceVariantColor);
        closeButton.setImageDrawable(closeIcon);
        closeButton.setScaleType(ImageView.ScaleType.CENTER_INSIDE);
        closeButton.setPadding(dp(12), dp(12), dp(12), dp(12));
        closeButton.setContentDescription("Close app drawer");
        closeButton.setFocusable(true);
        closeButton.setClickable(true);
        closeButton.setBackground(interactiveBackground(
                Color.TRANSPARENT, withAlpha(accentColor, 34),
                withAlpha(accentColor, 90), dp(homeControlRadiusDp())));
        closeButton.setOnClickListener(view -> closeSearchOverlay());
        return closeButton;
    }

    private void refreshDrawerChrome() {
        if (drawerPanel == null || drawerHeader == null || drawerCompactClose == null) {
            return;
        }
        float density = getResources().getDisplayMetrics().density;
        float availableHeightDp = searchOverlay != null && searchOverlay.getHeight() > 0
                && density > 0f
                ? searchOverlay.getHeight() / density
                : currentWindowHeightDp();
        boolean imeShort = imeBottomInset > 0 && availableHeightDp <= 180f;
        refreshDrawerPanelBounds(availableHeightDp, imeShort);
        float panelHeightDp = drawerPanel.getHeight() > 0 && density > 0f
                ? drawerPanel.getHeight() / density
                : currentWindowHeightDp();
        boolean compact = panelHeightDp <= 360f;
        // A 225dp portrait guest cannot fit a 24dp search glyph, a scaled
        // EditText, and two 48dp actions on one row. Keep the close action in
        // a title-less 48dp header at that width; the search row retains its
        // clear action and enough measured space for keyboard input. At wider
        // short windows the compact close remains in the same row.
        boolean narrow = currentWindowWidthDp() < 280f;
        boolean narrowCompact = compact && narrow;
        drawerHeader.setVisibility(imeShort
                ? View.GONE : (narrowCompact || !compact ? View.VISIBLE : View.GONE));
        drawerTitle.setVisibility(!imeShort && narrowCompact ? View.GONE : View.VISIBLE);
        drawerHeaderClose.setVisibility(!imeShort
                && (narrowCompact || !compact) ? View.VISIBLE : View.GONE);
        drawerCompactClose.setVisibility(imeShort || (compact && !narrow)
                ? View.VISIBLE : View.GONE);
    }

    /**
     * Edge-to-edge IME insets may leave a short landscape window whose fixed
     * 62dp drawer top margin consumes the entire usable height. Fit the panel
     * to the measured overlay while retaining one complete 52dp search row.
     */
    private void refreshDrawerPanelBounds(float availableHeightDp, boolean imeShort) {
        if (drawerPanel == null || searchOverlay == null) {
            return;
        }
        ViewGroup.LayoutParams rawParams = drawerPanel.getLayoutParams();
        if (!(rawParams instanceof FrameLayout.LayoutParams)) {
            return;
        }
        FrameLayout.LayoutParams params = (FrameLayout.LayoutParams) rawParams;
        int availableHeight = searchOverlay.getHeight();
        int desiredBottom = imeBottomInset > 0 ? dp(4) : dp(10);
        int minimumPanel = dp(imeShort ? 60 : drawerMinimumPanelHeightDp());
        int desiredTop = dp(62);
        if (availableHeight > 0) {
            int minimumTop = imeShort ? 0 : dp(statusBarInsetEstimateDp());
            desiredTop = Math.min(desiredTop,
                    Math.max(minimumTop,
                            availableHeight - desiredBottom - minimumPanel));
        }
        boolean changed = params.topMargin != desiredTop
                || params.bottomMargin != desiredBottom;
        if (changed) {
            params.topMargin = desiredTop;
            params.bottomMargin = desiredBottom;
            drawerPanel.setLayoutParams(params);
        }

        int horizontal = imeShort ? dp(8) : dp(16);
        int verticalTop = imeShort ? dp(4) : dp(14);
        int verticalBottom = imeShort ? dp(4) : dp(12);
        drawerPanel.setPadding(horizontal, verticalTop, horizontal, verticalBottom);
    }

    /**
     * Keep one measured drawer result row inside the initial short panel when
     * the IME is not occupying the window. GridView remains scrollable for
     * additional rows, but the first result does not start half off-screen.
     */
    private int drawerMinimumPanelHeightDp() {
        float density = getResources().getDisplayMetrics().density;
        if (density <= 0f) {
            return 92;
        }
        int rowHeightDp = Math.max(1, (int) Math.ceil(
                measuredLauncherTileHeightPx(drawerGrid) / density));
        int gridTopPaddingDp = ultraCompactLauncher() ? 4 : 18;
        int gridBottomPaddingDp = ultraCompactLauncher() ? 4 : 12;
        int measuredMinimum = 14 + 52 + gridTopPaddingDp
                + rowHeightDp + gridBottomPaddingDp + 12;
        return Math.max(92, measuredMinimum);
    }

    /**
     * Home-owned favorites only. This is deliberately inside the launcher
     * window, so it is not the Android taskbar and never appears over games or
     * other foreground apps.
     */
    private LinearLayout buildFavoritesDock() {
        LinearLayout dock = new LinearLayout(this);
        dock.setOrientation(LinearLayout.HORIZONTAL);
        dock.setGravity(Gravity.CENTER);
        int horizontalPadding = ultraCompactLauncher() ? 4 : 6;
        int verticalPadding = ultraCompactLauncher() ? 4 : 5;
        dock.setPadding(dp(horizontalPadding), dp(verticalPadding),
                dp(horizontalPadding), dp(verticalPadding));
        // Leave enough translucency for the bounded RenderNode wallpaper
        // frosting behind the dock. The frosted layer itself owns the opaque
        // fallback used when hardware effects are unavailable.
        dock.setBackground(roundRect(
                withAlpha(surfaceContainerColor, surfaceAlpha(168)),
                dp(homeSurfaceRadiusDp())));
        dock.setElevation(dp(5));
        dock.setContentDescription("Favorite apps");
        return dock;
    }

    private void applyFavoriteDockVisibility() {
        if (favoriteDock == null) {
            return;
        }
        int visibility = favoriteDockShouldBeVisible
                && !drawerAccessibilityModalActive ? View.VISIBLE : View.GONE;
        favoriteDock.setVisibility(visibility);
        if (frostedFavoriteDock == null) {
            return;
        }
        if (visibility != View.VISIBLE) {
            frostedFavoriteDock.setVisibility(visibility);
        } else if (favoriteDock.getWidth() > 0 && favoriteDock.getHeight() > 0) {
            syncFrostedBounds(favoriteDock, frostedFavoriteDock);
        } else {
            frostedFavoriteDock.setVisibility(View.INVISIBLE);
        }
    }

    private void updateFavoritesDock() {
        if (favoriteDock == null) {
            return;
        }
        favoriteDock.removeAllViews();
        ArrayList<AppEntry> favorites = new ArrayList<>();
        AppEntry settings = null;
        AppEntry files = null;
        AppEntry root = null;
        for (AppEntry app : allApps) {
            if (app.productIconKind == ICON_SETTINGS) {
                settings = app;
            } else if (app.productIconKind == ICON_FILES) {
                files = app;
            } else if (app.productIconKind == ICON_ROOT) {
                root = app;
            }
        }
        if (settings != null) {
            favorites.add(settings);
        }
        if (files != null) {
            favorites.add(files);
        }
        if (root != null) {
            favorites.add(root);
        }
        if (currentPlayStore != null) {
            favorites.add(currentPlayStore);
        }
        // A fifth slot is useful when a real user app exists, while never
        // inventing a game or a catalog tile for an empty guest.
        for (AppEntry app : allApps) {
            if (favorites.size() >= 5) {
                break;
            }
            if (app.rank > 0 && !DEFAULT_HIDDEN_PACKAGES.contains(app.packageName)) {
                favorites.add(app);
            }
        }
        // Search is a separate launchpad-style Home affordance. The dock is
        // reserved for favorite apps and never grows a sixth search button.
        int favoriteLimit = dockButtonCapacity();
        favoriteLimit = Math.max(0, Math.min(5, favoriteLimit));
        if (favorites.size() > favoriteLimit) {
            favorites.subList(favoriteLimit, favorites.size()).clear();
        }
        for (AppEntry app : favorites) {
            ImageButton button = new ImageButton(this);
            button.setImageDrawable(appIcon(app));
            button.setScaleType(ImageView.ScaleType.FIT_CENTER);
            button.setPadding(dp(compactLauncher() ? 5 : 6), dp(compactLauncher() ? 5 : 6),
                    dp(compactLauncher() ? 5 : 6), dp(compactLauncher() ? 5 : 6));
            button.setBackground(interactiveBackground(
                    Color.TRANSPARENT, withAlpha(accentColor, darkTheme ? 64 : 34),
                    withAlpha(accentColor, 96), dp(homeControlRadiusDp())));
            button.setContentDescription("Open " + app.label);
            button.setFocusable(true);
            button.setClickable(true);
            button.setOnClickListener(view -> launch(app.launchIntent, view));
            bindAppLongPress(button, app, button);
            LinearLayout.LayoutParams buttonParams = new LinearLayout.LayoutParams(
                    dp(dockIconDp()), dp(dockIconDp()));
            buttonParams.leftMargin = dp(3);
            buttonParams.rightMargin = dp(3);
            favoriteDock.addView(button, buttonParams);
        }
        favoriteDockShouldBeVisible = !favorites.isEmpty();
        if (drawerAccessibilityModalActive) {
            // Package broadcasts and configuration refreshes can rebuild the
            // dock while the drawer is already open. Reapply the existing
            // boundary without replacing its saved pre-drawer state.
            if (favoriteDockFocusBoundary == null) {
                favoriteDockFocusBoundary = blockHomeFocusBoundary(favoriteDock);
            } else {
                enforceBlockedHomeFocusBoundary(favoriteDock);
            }
        }
        applyFavoriteDockVisibility();
    }

    private FrameLayout.LayoutParams searchOverlayParams() {
        FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT);
        params.bottomMargin = 0;
        return params;
    }

    /**
     * Makes the visual drawer modal to native accessibility and keyboard
     * focus. The drawer and Home are siblings in the root FrameLayout, so
     * bringToFront() alone leaves Home descendants in the traversal order.
     */
    private void setDrawerAccessibilityModal(boolean open) {
        if (open) {
            if (drawerAccessibilityModalActive) {
                return;
            }
            drawerAccessibilityModalActive = true;

            if (appsGrid != null) {
                homeGridVisibilityBeforeDrawer = appsGrid.getVisibility();
                homeGridVisibilityCaptured = true;
                // Blocking focus/accessibility on the parent is not enough
                // for every Android 16 hierarchy provider: recycled tile
                // children can still be reported behind a sibling overlay.
                // Removing the grid from visibility makes the modal boundary
                // real while retaining its measured size and scroll state.
                appsGrid.setVisibility(View.INVISIBLE);
            }

            View focused = getCurrentFocus();
            if (focused != null && focused != homeRoot
                    && !isDescendantOf(focused, searchOverlay)) {
                homeFocusBeforeDrawer = focused;
            }

            // Hide the complete Home subtree from TalkBack/uiautomator and
            // block Tab/DPAD traversal from entering recycled grid cells.
            homeGridFocusBoundary = blockHomeFocusBoundary(appsGrid);
            // Compact Home keeps the GridView inside a ScrollView. Block that
            // parent too so keyboard focus cannot land on the scroll boundary
            // and then re-enter the Home subtree behind the drawer.
            compactHomeFocusBoundary = blockHomeFocusBoundary(compactHomeScroll);
            // The Home-only dock is a separate sibling in regular layouts and
            // a child of the fixed compact slot. Keep its regenerated buttons
            // out of both accessibility and keyboard traversal as well.
            favoriteDockFocusBoundary = blockHomeFocusBoundary(favoriteDock);
            applyFavoriteDockVisibility();

            if (searchOverlay != null) {
                searchOverlay.setImportantForAccessibility(
                        View.IMPORTANT_FOR_ACCESSIBILITY_YES);
                if (Build.VERSION.SDK_INT >= 28) {
                    searchOverlay.setAccessibilityPaneTitle("App drawer");
                }
            }
            if (drawerPanel != null) {
                drawerPanel.setImportantForAccessibility(
                        View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            }
            return;
        }

        if (!drawerAccessibilityModalActive) {
            return;
        }
        if (searchOverlay != null) {
            searchOverlay.setImportantForAccessibility(
                    View.IMPORTANT_FOR_ACCESSIBILITY_AUTO);
        }
        if (drawerPanel != null) {
            drawerPanel.setImportantForAccessibility(
                    View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        }
        restoreHomeFocusBoundary(homeGridFocusBoundary);
        restoreHomeFocusBoundary(compactHomeFocusBoundary);
        restoreHomeFocusBoundary(favoriteDockFocusBoundary);
        homeGridFocusBoundary = null;
        compactHomeFocusBoundary = null;
        favoriteDockFocusBoundary = null;

        drawerAccessibilityModalActive = false;
        if (homeGridVisibilityCaptured && appsGrid != null) {
            appsGrid.setVisibility(homeGridVisibilityBeforeDrawer);
        }
        homeGridVisibilityCaptured = false;
        applyFavoriteDockVisibility();
        View focusCandidate = homeFocusBeforeDrawer;
        homeFocusBeforeDrawer = null;
        Runnable restoreFocus = () -> {
            // A close callback can remain queued while the user opens the
            // drawer again. Never let that stale callback steal drawer focus.
            if (drawerAccessibilityModalActive
                    || (searchOverlay != null
                    && searchOverlay.getVisibility() == View.VISIBLE)) {
                return;
            }
            restoreHomeFocus(focusCandidate);
        };
        View layoutAnchor = searchPill != null ? searchPill : appsGrid;
        if (layoutAnchor != null) {
            // The search pill/dock become visible in the same close pass. Post
            // the request so a rebuilt or recycled Home tile can rejoin the
            // focus tree before restoration is attempted.
            layoutAnchor.post(restoreFocus);
        } else {
            restoreFocus.run();
        }
    }

    private FocusBoundaryState blockHomeFocusBoundary(ViewGroup boundary) {
        if (boundary == null) {
            return null;
        }
        FocusBoundaryState state = new FocusBoundaryState(boundary);
        enforceBlockedHomeFocusBoundary(boundary);
        return state;
    }

    private void enforceBlockedHomeFocusBoundary(ViewGroup boundary) {
        if (boundary == null) {
            return;
        }
        boundary.setImportantForAccessibility(
                View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
        boundary.setDescendantFocusability(ViewGroup.FOCUS_BLOCK_DESCENDANTS);
        boundary.setFocusable(false);
        boundary.setFocusableInTouchMode(false);
        boundary.clearFocus();
    }

    private void restoreHomeFocusBoundary(FocusBoundaryState state) {
        if (state == null || state.view == null) {
            return;
        }
        state.view.setImportantForAccessibility(state.importantForAccessibility);
        state.view.setDescendantFocusability(state.descendantFocusability);
        state.view.setFocusable(state.focusable);
        state.view.setFocusableInTouchMode(state.focusableInTouchMode);
    }

    private void restoreHomeFocus(View candidate) {
        // Search is the stable Home entry point after dismissing the drawer;
        // a recycled tile that happened to be focused before opening must not
        // steal focus back from it.
        if (canRestoreHomeFocus(searchPill) && searchPill.requestFocus()) {
            return;
        }
        if (canRestoreHomeFocus(candidate) && candidate.requestFocus()) {
            return;
        }
        if (canRestoreHomeFocus(appsGrid)) {
            appsGrid.requestFocus();
        }
    }

    private boolean canRestoreHomeFocus(View view) {
        return view != null
                && view != homeRoot
                && view.isAttachedToWindow()
                && view.getVisibility() == View.VISIBLE
                && view.isShown()
                && view.isFocusable();
    }

    private boolean isDescendantOf(View view, View ancestor) {
        if (view == null || ancestor == null) {
            return false;
        }
        View current = view;
        while (current != null) {
            if (current == ancestor) {
                return true;
            }
            android.view.ViewParent parent = current.getParent();
            current = parent instanceof View ? (View) parent : null;
        }
        return false;
    }

    private void openSearchOverlay() {
        if (searchOverlay == null || searchField == null) {
            return;
        }
        final int transition = ++searchTransitionGeneration;
        final boolean wasVisible = searchOverlay.getVisibility() == View.VISIBLE;
        cancelSearchSurfaceAnimations();
        setDrawerAccessibilityModal(true);
        if (searchPill != null) {
            searchPill.setVisibility(View.GONE);
        }
        if (frostedSearchPill != null) {
            frostedSearchPill.setVisibility(View.GONE);
        }
        searchOverlay.setVisibility(View.VISIBLE);
        if (!wasVisible) {
            searchOverlay.setAlpha(0f);
        } else if (searchOverlay.getAlpha() <= 0.01f) {
            searchOverlay.setAlpha(0f);
        }
        if (drawerPanel != null) {
            if (!wasVisible || drawerPanel.getAlpha() <= 0.01f) {
                drawerPanel.setAlpha(0f);
            }
            if (!wasVisible || drawerPanel.getScaleX() <= SEARCH_OPEN_SCALE + 0.001f) {
                drawerPanel.setScaleX(SEARCH_OPEN_SCALE);
                drawerPanel.setScaleY(SEARCH_OPEN_SCALE);
            }
        }
        // The Home empty state is a sibling of the drawer in the root frame.
        // Bring the drawer above it even after restoring a no-match query.
        searchOverlay.bringToFront();
        if (emptyState != null) {
            emptyState.setVisibility(View.GONE);
        }
        filterApps(searchField.getText().toString());
        searchOverlay.post(this::refreshDrawerChrome);
        searchField.requestFocus();
        searchField.setSelection(searchField.length());
        InputMethodManager manager =
                (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
        if (manager != null) {
            manager.showSoftInput(searchField, InputMethodManager.SHOW_IMPLICIT);
        }
        if (animationsEnabled()) {
            searchOverlay.animate()
                    .alpha(1f)
                    .setDuration(motionDuration(SEARCH_OPEN_DURATION_MS))
                    .setInterpolator(SEARCH_MOTION)
                    .start();
            if (drawerPanel != null) {
                drawerPanel.animate()
                        .alpha(1f)
                        .scaleX(1f)
                        .scaleY(1f)
                        .setDuration(motionDuration(SEARCH_OPEN_DURATION_MS))
                        .setInterpolator(SEARCH_MOTION)
                        .withEndAction(() -> {
                            if (transition != searchTransitionGeneration
                                    || searchOverlay.getVisibility() != View.VISIBLE) {
                                return;
                            }
                            drawerPanel.setAlpha(1f);
                            drawerPanel.setScaleX(1f);
                            drawerPanel.setScaleY(1f);
                        })
                        .start();
            }
        } else {
            searchOverlay.setAlpha(1f);
            if (drawerPanel != null) {
                drawerPanel.setAlpha(1f);
                drawerPanel.setScaleX(1f);
                drawerPanel.setScaleY(1f);
            }
        }
    }

    private void closeSearchOverlay() {
        if (searchOverlay == null || searchField == null) {
            return;
        }
        if (searchOverlay.getVisibility() != View.VISIBLE) {
            return;
        }
        final int transition = ++searchTransitionGeneration;
        cancelSearchSurfaceAnimations();
        searchField.setText("");
        searchField.clearFocus();
        hideKeyboard(searchField);
        if (!animationsEnabled()) {
            finishCloseSearchOverlay(transition);
            return;
        }
        searchOverlay.animate()
                .alpha(0f)
                .setDuration(motionDuration(SEARCH_CLOSE_DURATION_MS))
                .setInterpolator(SEARCH_MOTION)
                .start();
        if (drawerPanel == null) {
            finishCloseSearchOverlay(transition);
            return;
        }
        drawerPanel.animate()
                .alpha(0f)
                .scaleX(SEARCH_OPEN_SCALE)
                .scaleY(SEARCH_OPEN_SCALE)
                .setDuration(motionDuration(SEARCH_CLOSE_DURATION_MS))
                .setInterpolator(SEARCH_MOTION)
                .withEndAction(() -> finishCloseSearchOverlay(transition))
                .start();
    }

    private void cancelSearchSurfaceAnimations() {
        if (searchOverlay != null) {
            searchOverlay.animate().cancel();
        }
        if (drawerPanel != null) {
            drawerPanel.animate().cancel();
        }
    }

    private void finishCloseSearchOverlay(int transition) {
        if (transition != searchTransitionGeneration || searchOverlay == null) {
            return;
        }
        searchOverlay.setVisibility(View.GONE);
        searchOverlay.setAlpha(1f);
        if (drawerPanel != null) {
            drawerPanel.setAlpha(1f);
            drawerPanel.setScaleX(1f);
            drawerPanel.setScaleY(1f);
        }
        if (searchPill != null) {
            searchPill.setVisibility(View.VISIBLE);
        }
        if (frostedSearchPill != null) {
            frostedSearchPill.setVisibility(View.VISIBLE);
        }
        updateFavoritesDock();
        // The query change above was observed while the drawer was still
        // visible. Re-evaluate once it is gone so a genuinely empty Home can
        // show its own message without leaking the drawer state.
        filterApps(searchField.getText().toString());
        setDrawerAccessibilityModal(false);
    }

    private void hideKeyboard(View view) {
        InputMethodManager manager =
                (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
        if (manager != null && view != null) {
            manager.hideSoftInputFromWindow(view.getWindowToken(), 0);
        }
    }

    /**
     * Show the small, native action menu for one installed application.
     *
     * The anchor is the real launcher tile or dock button, so Android owns the
     * menu placement, focus, dismissal, and accessibility announcement. The
     * App info intent is scoped to this tile's package; it never guesses from
     * the current task or from a recycled view.
     */
    private void openAppContextMenu(AppEntry app, View anchor, View launchSource) {
        if (app == null || anchor == null || app.packageName == null
                || app.packageName.length() == 0 || isFinishing()
                || isDestroyed()) {
            return;
        }

        PopupMenu popup = new PopupMenu(this, anchor);
        Menu menu = popup.getMenu();
        menu.add(Menu.NONE, APP_MENU_OPEN, Menu.NONE, "Open");
        menu.add(Menu.NONE, APP_MENU_INFO, Menu.NONE, "App info");
        if (isUninstallable(app)) {
            menu.add(Menu.NONE, APP_MENU_UNINSTALL, Menu.NONE, "Uninstall");
        }
        popup.setOnMenuItemClickListener(item -> {
            if (item.getItemId() == APP_MENU_OPEN) {
                launch(app.launchIntent, launchSource);
                return true;
            }
            if (item.getItemId() == APP_MENU_INFO) {
                Intent details = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS);
                details.setData(Uri.fromParts("package", app.packageName, null));
                try {
                    startActivity(details);
                } catch (ActivityNotFoundException exception) {
                    Toast.makeText(this, "App info isn't available", Toast.LENGTH_SHORT)
                            .show();
                } catch (SecurityException exception) {
                    Toast.makeText(this, "Android blocked App info", Toast.LENGTH_SHORT)
                            .show();
                }
                return true;
            }
            if (item.getItemId() == APP_MENU_UNINSTALL) {
                requestUninstall(app);
                return true;
            }
            return false;
        });
        popup.show();
    }

    /**
     * System packages and the launcher-owned tools stay managed by the image;
     * a user-installed package can use Android's own confirmation surface.
     * This keeps destructive confirmation, rollback/error text, and package
     * state changes in PackageInstaller instead of imitating them in Home.
     */
    private boolean isUninstallable(AppEntry app) {
        if (app == null || app.packageName == null
                || app.packageName.length() == 0
                || getPackageName().equals(app.packageName)
                || PLAY_STORE_PACKAGE.equals(app.packageName)
                || ROOT_MANAGER_PACKAGE.equals(app.packageName)
                || app.productIconKind != ICON_NONE) {
            return false;
        }
        try {
            ApplicationInfo info = packageManager.getApplicationInfo(app.packageName, 0);
            int protectedFlags = ApplicationInfo.FLAG_SYSTEM
                    | ApplicationInfo.FLAG_UPDATED_SYSTEM_APP;
            return (info.flags & protectedFlags) == 0;
        } catch (PackageManager.NameNotFoundException ignored) {
            return false;
        }
    }

    private void requestUninstall(AppEntry app) {
        if (!isUninstallable(app)) {
            return;
        }
        Intent uninstall = new Intent(Intent.ACTION_UNINSTALL_PACKAGE);
        uninstall.setData(Uri.parse("package:" + app.packageName));
        uninstall.putExtra(Intent.EXTRA_RETURN_RESULT, true);
        try {
            startActivity(uninstall);
        } catch (ActivityNotFoundException exception) {
            Toast.makeText(this, "Android's uninstall screen isn't available",
                    Toast.LENGTH_SHORT).show();
        } catch (SecurityException exception) {
            Toast.makeText(this, "Android blocked uninstall for this app",
                    Toast.LENGTH_SHORT).show();
        }
    }

    /**
     * Bind a deterministic long-press action to a recycled app control.
     *
     * Clearing the listener alone does not make the old View non-long-clickable
     * on every platform implementation. Reset the flag before binding the
     * current app so a tile never carries a previous Settings action into a
     * different package.
     */
    private void bindAppLongPress(View target, AppEntry app, View launchSource) {
        target.setOnLongClickListener(null);
        target.setLongClickable(false);
        if (app != null && app.productIconKind == ICON_SETTINGS) {
            target.setOnLongClickListener(view -> {
                openHomeSettingsPopup();
                return true;
            });
        } else if (app != null) {
            target.setOnLongClickListener(view -> {
                openAppContextMenu(app, view, launchSource);
                return true;
            });
        }
        target.setLongClickable(app != null);
    }

    private void openHomeSettingsPopup() {
        if (isFinishing()) {
            return;
        }
        if (homeSettingsDialog != null && homeSettingsDialog.isShowing()) {
            return;
        }

        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        int horizontal = dp(24);
        int vertical = dp(4);
        content.setPadding(horizontal, vertical, horizontal, 0);

        TextView explanation = label(
                "Choose which apps appear on your Home screen.", 14,
                Color.argb(205, 255, 255, 255));
        explanation.setIncludeFontPadding(false);
        explanation.setPadding(0, 0, 0, dp(12));
        content.addView(explanation, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        Switch systemApps = new Switch(this);
        systemApps.setText("Show system apps");
        systemApps.setTextSize(15);
        systemApps.setChecked(showAllApps);
        systemApps.setContentDescription("Show system apps in the launcher");
        systemApps.setOnCheckedChangeListener((buttonView, checked) -> {
            showAllApps = checked;
            if (preferences != null) {
                preferences.edit().putBoolean(PREF_SHOW_ALL_APPS, checked).apply();
            }
            filterApps(searchField == null ? "" : searchField.getText().toString());
        });
        content.addView(systemApps, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(48)));

        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("Home settings")
                .setView(content)
                .setPositiveButton("Done", null)
                .create();
        homeSettingsDialog = dialog;
        dialog.setOnShowListener(ignored -> {
            Window window = dialog.getWindow();
            if (window != null) {
                window.setBackgroundDrawable(roundRect(
                        withAlpha(surfaceColor, 255), dp(homeSurfaceRadiusDp())));
            }
        });
        dialog.setOnDismissListener(value -> homeSettingsDialog = null);
        dialog.show();
    }

    private void refreshApps() {
        final Map<String, AppEntry> byPackage = new HashMap<>();
        Intent launcherIntent = new Intent(Intent.ACTION_MAIN);
        launcherIntent.addCategory(Intent.CATEGORY_LAUNCHER);
        List<ResolveInfo> resolved = packageManager.queryIntentActivities(launcherIntent, 0);
        for (ResolveInfo resolveInfo : resolved) {
            ActivityInfo activityInfo = resolveInfo.activityInfo;
            if (activityInfo == null || activityInfo.packageName == null
                    || getPackageName().equals(activityInfo.packageName)) {
                continue;
            }
            String packageName = activityInfo.packageName;
            if (byPackage.containsKey(packageName)) {
                continue;
            }
            CharSequence loadedLabel = resolveInfo.loadLabel(packageManager);
            String label = loadedLabel == null ? packageName : loadedLabel.toString();
            Intent launchIntent = new Intent(Intent.ACTION_MAIN);
            launchIntent.addCategory(Intent.CATEGORY_LAUNCHER);
            launchIntent.setClassName(packageName, activityInfo.name);
            launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
            byPackage.put(packageName, new AppEntry(packageName, label, launchIntent, 1, ICON_NONE));
        }

        currentPlayStore = playStoreEntry();
        if (currentPlayStore != null) {
            byPackage.put(PLAY_STORE_PACKAGE, currentPlayStore);
        }

        Intent settingsIntent = new Intent(Settings.ACTION_SETTINGS);
        ResolveInfo settingsResolve = packageManager.resolveActivity(settingsIntent, 0);
        if (settingsResolve != null) {
            CharSequence loadedSettingsLabel = settingsResolve.loadLabel(packageManager);
            String settingsLabel = loadedSettingsLabel == null
                    ? "Settings" : loadedSettingsLabel.toString();
            byPackage.put("com.android.settings", new AppEntry(
                    "com.android.settings", settingsLabel, settingsIntent, 0, ICON_SETTINGS));
        }

        Intent rootIntent = packageManager.getLaunchIntentForPackage(ROOT_MANAGER_PACKAGE);
        if (rootIntent != null) {
            rootIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
            byPackage.put(ROOT_MANAGER_PACKAGE, new AppEntry(
                    ROOT_MANAGER_PACKAGE, "MeoMeo Root", rootIntent, 0, ICON_ROOT));
        }

        Intent filesIntent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        filesIntent.addCategory(Intent.CATEGORY_OPENABLE);
        filesIntent.setType("*/*");
        ResolveInfo filesResolve = packageManager.resolveActivity(filesIntent, 0);
        if (filesResolve != null && filesResolve.activityInfo != null) {
            String filesPackage = filesResolve.activityInfo.packageName;
            filesIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            byPackage.put(filesPackage, new AppEntry(
                    filesPackage, "Files", filesIntent, 0, ICON_FILES));
        }

        allApps.clear();
        allApps.addAll(byPackage.values());
        Collections.sort(allApps, new Comparator<AppEntry>() {
            @Override
            public int compare(AppEntry left, AppEntry right) {
                if (left.rank != right.rank) {
                    return left.rank - right.rank;
                }
                int labelOrder = left.label.toLowerCase(Locale.ROOT)
                        .compareTo(right.label.toLowerCase(Locale.ROOT));
                return labelOrder != 0 ? labelOrder : left.packageName.compareTo(right.packageName);
            }
        });
        updateFavoritesDock();
        filterApps(searchField == null ? "" : searchField.getText().toString());
        restorePendingHomePosition();
    }

    private void restorePendingHomePosition() {
        if (!pendingHomeRestore || appsGrid == null || appsAdapter == null
                || appsAdapter.getCount() == 0) {
            return;
        }
        final int position = Math.min(pendingHomePosition, appsAdapter.getCount() - 1);
        final int top = pendingHomeTop;
        pendingHomeRestore = false;
        appsGrid.post(() -> appsGrid.setSelectionFromTop(position, top));
    }

    private AppEntry playStoreEntry() {
        Intent launchIntent = packageManager.getLaunchIntentForPackage(PLAY_STORE_PACKAGE);
        if (launchIntent == null) {
            return null;
        }
        try {
            ApplicationInfo info = packageManager.getApplicationInfo(PLAY_STORE_PACKAGE, 0);
            CharSequence loadedLabel = info.loadLabel(packageManager);
            String label = loadedLabel == null ? "Play Store" : loadedLabel.toString();
            launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
            return new AppEntry(PLAY_STORE_PACKAGE, label, launchIntent, 0, ICON_NONE);
        } catch (PackageManager.NameNotFoundException ignored) {
            return null;
        }
    }

    private void filterApps(String query) {
        String normalized = query == null ? "" : query.trim().toLowerCase(Locale.ROOT);
        visibleApps.clear();
        for (AppEntry app : allApps) {
            boolean hiddenByDefault = DEFAULT_HIDDEN_PACKAGES.contains(app.packageName);
            if (!showAllApps && hiddenByDefault && app.productIconKind == ICON_NONE) {
                continue;
            }
            if (normalized.length() == 0
                    || app.label.toLowerCase(Locale.ROOT).contains(normalized)
                    || app.packageName.toLowerCase(Locale.ROOT).contains(normalized)) {
                visibleApps.add(app);
            }
        }
        if (appsAdapter != null) {
            appsAdapter.notifyDataSetChanged();
        }
        if (compactHomeScrollable && appsGrid != null) {
            // The outer flow owns vertical scrolling, so its GridView child
            // must grow whenever filtering changes the row count. Recompute
            // columns in the same pass: the first PackageManager result can
            // arrive after the initial empty-grid layout, and otherwise a
            // four-app large-font Home would remain at the provisional
            // three-column count until an unrelated global-layout event.
            appsGrid.post(() -> {
                refreshAdaptiveColumns(homeRoot);
                refreshCompactHomeGridHeight();
                refreshCompactHomeContentHeight();
            });
        }
        boolean drawerVisible = searchOverlay != null
                && searchOverlay.getVisibility() == View.VISIBLE;
        if (emptyState != null) {
            boolean empty = visibleApps.isEmpty();
            emptyState.setVisibility(empty && !drawerVisible ? View.VISIBLE : View.GONE);
            if (empty) {
                emptyState.setText(normalized.length() == 0
                        ? "No apps to show"
                        : "No matching apps");
            }
        }
        if (drawerEmptyState != null) {
            drawerEmptyState.setVisibility(visibleApps.isEmpty() && drawerVisible
                    ? View.VISIBLE : View.GONE);
        }
    }

    private void launch(Intent intent, View source) {
        if (intent == null) {
            return;
        }
        try {
            ActivityOptions options = launchScaleUpOptions(source);
            if (options != null) {
                startActivity(intent, options.toBundle());
            } else {
                startActivity(intent);
            }
        } catch (ActivityNotFoundException exception) {
            Toast.makeText(this, "This app isn't available", Toast.LENGTH_SHORT).show();
        } catch (SecurityException exception) {
            Toast.makeText(this, "Android blocked this app", Toast.LENGTH_SHORT).show();
        }
    }

    /**
     * Uses the real, currently visible launcher control as the scale-up
     * origin. A detached or clipped control falls back to Android's normal
     * task transition instead of animating from stale recycled-cell bounds.
     * The framework still owns the incoming activity's final transition; the
     * Home process cannot provide a cross-task shared-element morph.
     */
    private ActivityOptions launchScaleUpOptions(View source) {
        if (source == null || !animationsEnabled() || source.getWindowToken() == null
                || !source.isShown() || source.getAlpha() <= 0.01f
                || source.getWidth() <= 0 || source.getHeight() <= 0) {
            return null;
        }
        Rect visible = new Rect();
        if (!source.getGlobalVisibleRect(visible)
                || visible.width() != source.getWidth()
                || visible.height() != source.getHeight()) {
            // A recycled GridView child can remain attached while only part
            // of its icon is visible. Fall back to the framework task
            // transition instead of animating from stale coordinates.
            return null;
        }
        return ActivityOptions.makeScaleUpAnimation(
                source, 0, 0, source.getWidth(), source.getHeight());
    }

    /**
     * Configure only the HOME activity's own top-of-task transitions. The
     * product framework overlay owns the separate-task fallback transition;
     * this activity does not fake a moving icon overlay or claim to control
     * another package's window.
     */
    private void configureActivityTransitions() {
        if (Build.VERSION.SDK_INT < 34) {
            return;
        }
        if (!animationsEnabled()) {
            clearOverrideActivityTransition(Activity.OVERRIDE_TRANSITION_OPEN);
            clearOverrideActivityTransition(Activity.OVERRIDE_TRANSITION_CLOSE);
            return;
        }
        int enter = getResources().getIdentifier(
                "meomeo_home_enter", "anim", getPackageName());
        int exit = getResources().getIdentifier(
                "meomeo_home_exit", "anim", getPackageName());
        if (enter == 0 || exit == 0) {
            return;
        }
        // OPEN is used when HOME becomes visible. CLOSE removes the old
        // slide when HOME itself leaves for a launched app; the incoming
        // activity still receives the source-bounded scale-up bounds. The
        // framework task overlay handles the separate-task fallback.
        overrideActivityTransition(Activity.OVERRIDE_TRANSITION_OPEN, enter, 0);
        overrideActivityTransition(Activity.OVERRIDE_TRANSITION_CLOSE, 0, exit);
    }

    private boolean animationsEnabled() {
        return globalAnimationScale(Settings.Global.ANIMATOR_DURATION_SCALE)
                > 0f
                && globalAnimationScale(Settings.Global.TRANSITION_ANIMATION_SCALE)
                > 0f
                && globalAnimationScale(Settings.Global.WINDOW_ANIMATION_SCALE)
                > 0f;
    }

    private long motionDuration(long normalDurationMillis) {
        return MeoMeoMotion.durationMillis(normalDurationMillis, getContentResolver());
    }

    private float globalAnimationScale(String key) {
        try {
            return Settings.Global.getFloat(getContentResolver(), key, 1f);
        } catch (RuntimeException ignored) {
            return 1f;
        }
    }

    private Drawable appIcon(AppEntry app) {
        // Product-owned utility entries use one official Phosphor Regular glyph
        // set. PackageManager remains the source of truth for Play Store and
        // every third-party/user app, so their branding is never substituted.
        Drawable productIcon = productIcon(app);
        if (productIcon != null) {
            return productIcon;
        }

        // Installed adaptive icons retain their Android artwork, safe zone,
        // and framework-owned mask. Legacy artwork receives one neutral Home
        // container below; it must not become a second mask around an adaptive
        // icon.
        Drawable icon = loadIconForPackage(app.packageName, android.R.drawable.sym_def_app_icon);
        if (icon instanceof AdaptiveIconDrawable) {
            return icon;
        }
        return new IconTileDrawable(icon, withAlpha(surfaceContainerHighColor, surfaceAlpha(242)), 0.16f);
    }

    /**
     * Returns a native vector for an icon owned by MeoMeoHome itself.
     *
     * The resource names deliberately avoid a generated R reference: the
     * lightweight build compiles Java before aapt2 links resources. A missing
     * vector therefore degrades to the installed package icon instead of
     * making the launcher fail to start.
     */
    private Drawable productIcon(AppEntry app) {
        if (app == null) {
            return null;
        }
        String iconName;
        switch (app.productIconKind) {
            case ICON_SETTINGS:
                iconName = "gear";
                break;
            case ICON_FILES:
                iconName = "folder_simple";
                break;
            case ICON_ROOT:
                iconName = "shield_check";
                break;
            default:
                return null;
        }
        // Product shortcuts retain a small, stable identity palette while
        // launcher actions remain dynamic monochrome controls. The Regular
        // glyph is kept inside a generous optical inset so it does not crowd
        // the adaptive mask at high density or enlarged accessibility scale.
        Drawable glyph = phosphorRegularIcon(iconName, Color.WHITE);
        if (glyph == null) {
            return null;
        }
        return new IconTileDrawable(
                glyph,
                withAlpha(productIconBackground(app.productIconKind), surfaceAlpha(242)),
                0.21f);
    }

    private int productIconBackground(int productIconKind) {
        switch (productIconKind) {
            case ICON_SETTINGS:
                return Color.rgb(61, 109, 210);
            case ICON_FILES:
                return Color.rgb(169, 104, 17);
            case ICON_ROOT:
                return Color.rgb(105, 73, 170);
            default:
                return surfaceContainerHighColor;
        }
    }

    /**
     * Loads one of the official Phosphor Regular vectors shipped in this APK.
     * The source attribution, pinned upstream revision, and hashes live in
     * ASSET-SOURCES.md; runtime tinting keeps the glyph in the active dynamic
     * palette without baking a product-specific color into the asset.
     */
    private Drawable phosphorRegularIcon(String name, int tint) {
        if (name == null || name.length() == 0) {
            return null;
        }
        int resourceId = getResources().getIdentifier(
                "phosphor_" + name + "_regular", "drawable", getPackageName());
        if (resourceId == 0) {
            return null;
        }
        Drawable icon = getDrawableSafe(resourceId);
        if (icon == null) {
            return null;
        }
        icon = icon.mutate();
        icon.setTint(tint);
        return icon;
    }

    private Drawable loadIconForPackage(String packageName, int fallbackResource) {
        Drawable.ConstantState cachedState;
        synchronized (iconCache) {
            cachedState = iconCache.get(packageName);
        }
        if (cachedState != null) {
            return cachedState.newDrawable(getResources());
        }
        try {
            ApplicationInfo info = packageManager.getApplicationInfo(packageName, 0);
            Drawable icon = info.loadIcon(packageManager);
            if (icon != null) {
                Drawable.ConstantState state = icon.getConstantState();
                if (state != null) {
                    synchronized (iconCache) {
                        iconCache.put(packageName, state);
                    }
                    return state.newDrawable(getResources());
                }
                return icon;
            }
        } catch (PackageManager.NameNotFoundException ignored) {
            // The entry remains visible only when it has a valid launch intent.
        }
        return fallbackResource == 0 ? null : getDrawableSafe(fallbackResource);
    }

    private void invalidateIcon(String packageName) {
        synchronized (iconCache) {
            iconCache.remove(packageName);
        }
    }

    /**
     * Provides transient interaction feedback without putting a visible
     * rounded plate behind every installed app. The launcher background stays
     * wallpaper-first; Android still gets a bounded ripple and a keyboard
     * focus cue on the actual 48dp target.
     */
    private Drawable tileFeedback() {
        int radius = dp(MeoMeoDesignTokens.ROW_RADIUS_DP);
        StateListDrawable content = new StateListDrawable();
        content.addState(new int[] {android.R.attr.state_focused}, strokeRect(
                withAlpha(accentColor, darkTheme ? 30 : 22),
                withAlpha(accentColor, darkTheme ? 210 : 170), radius));
        content.addState(new int[] {android.R.attr.state_hovered},
                roundRect(withAlpha(accentColor, darkTheme ? 30 : 18), radius));
        content.addState(new int[] {android.R.attr.state_enabled},
                roundRect(Color.TRANSPARENT, radius));
        content.addState(new int[0], roundRect(Color.TRANSPARENT, radius));
        if (Build.VERSION.SDK_INT < 21) {
            return content;
        }
        return new RippleDrawable(
                ColorStateList.valueOf(withAlpha(accentColor, darkTheme ? 90 : 64)),
                content,
                roundRect(Color.WHITE, radius));
    }

    private Drawable interactiveBackground(
            int normalColor, int focusedColor, int ripple, int radius) {
        StateListDrawable states = new StateListDrawable();
        states.addState(new int[] {android.R.attr.state_pressed},
                roundRect(focusedColor, radius));
        states.addState(new int[] {android.R.attr.state_hovered},
                roundRect(focusedColor, radius));
        states.addState(new int[] {android.R.attr.state_focused},
                roundRect(focusedColor, radius));
        states.addState(new int[] {android.R.attr.state_enabled},
                roundRect(normalColor, radius));
        states.addState(new int[0], roundRect(normalColor, radius));
        if (Build.VERSION.SDK_INT >= 21) {
            return new RippleDrawable(ColorStateList.valueOf(ripple), states, null);
        }
        return states;
    }

    private TextView label(String text, float size, int color) {
        TextView view = new TextView(this);
        view.setText(text);
        view.setTextSize(size);
        view.setTextColor(color);
        return view;
    }

    private Drawable roundRect(int color, int radius) {
        return MeoMeoContinuousCornerDrawable.create(
                color, radius, Color.TRANSPARENT, 0f);
    }

    private Drawable strokeRect(int color, int strokeColor, int radius) {
        return MeoMeoContinuousCornerDrawable.create(
                color, radius, strokeColor, dp(1));
    }

    private Drawable getDrawableSafe(int resourceId) {
        try {
            return getDrawable(resourceId);
        } catch (RuntimeException ignored) {
            return null;
        }
    }

    private int dp(int value) {
        return MeoMeoDensity.dp(getResources(), value);
    }

    private int homeSurfaceRadiusDp() {
        return MeoMeoDesignTokens.surfaceRadiusDp(compactLauncher());
    }

    private int homeControlRadiusDp() {
        return MeoMeoDesignTokens.controlRadiusDp(compactLauncher());
    }

    private float displayHeightDp() {
        return getResources().getDisplayMetrics().heightPixels
                / getResources().getDisplayMetrics().density;
    }

    private float displayWidthDp() {
        return getResources().getDisplayMetrics().widthPixels
                / getResources().getDisplayMetrics().density;
    }

    private float currentWindowWidthDp() {
        float density = getResources().getDisplayMetrics().density;
        if (Build.VERSION.SDK_INT >= 30) {
            try {
                Rect bounds = getWindowManager().getCurrentWindowMetrics().getBounds();
                if (bounds.width() > 0 && density > 0f) {
                    return bounds.width() / density;
                }
            } catch (RuntimeException ignored) {
                // Fall back during a headless/configuration-transition window.
            }
        }
        return displayWidthDp();
    }

    private float currentWindowHeightDp() {
        float density = getResources().getDisplayMetrics().density;
        if (Build.VERSION.SDK_INT >= 30) {
            try {
                Rect bounds = getWindowManager().getCurrentWindowMetrics().getBounds();
                if (bounds.height() > 0 && density > 0f) {
                    return bounds.height() / density;
                }
            } catch (RuntimeException ignored) {
                // Fall back during a headless/configuration-transition window.
            }
        }
        return displayHeightDp();
    }

    private boolean compactLauncher() {
        // 420dp leaves enough room for two normal rows plus the home controls.
        // Below that, compact cells preserve the five-column default while
        // allowing the measured reference-caption policy to use three or
        // four columns on a narrow width and keep labels above the protected
        // dock/search region.
        return Math.min(currentWindowHeightDp(), currentWindowWidthDp()) < 420f;
    }

    /**
     * The 400 x 225dp accessibility case keeps the native 48dp touch target
     * and the five-column default at normal text metrics. A large reference
     * caption can move the grid to four or three columns; the icon remains
     * content inside the tile and the tile itself remains the focus and touch
     * target. This is a geometry adaptation, never a font-scale clamp.
     */
    private boolean ultraCompactLauncher() {
        return Math.min(currentWindowHeightDp(), currentWindowWidthDp()) <= 240f;
    }

    private int compactHomeSearchTopMarginDp() {
        return 4;
    }

    private boolean compactSearchIconOnly() {
        float fontScale = getResources().getConfiguration().fontScale;
        return compactHomeScrollable && fontScale >= 1.5f;
    }

    private int compactHomeSearchMinHeightDp() {
        return 48;
    }

    private int compactHomeFlowGapDp() {
        return 4;
    }

    private int compactHomeGridEdgePaddingTopDp() {
        return 2;
    }

    private int compactHomeGridEdgePaddingBottomDp() {
        return 2;
    }

    private int compactHomeDockBottomMarginDp() {
        return 4;
    }

    private int compactHomeContentBottomPaddingDp() {
        // GridView already includes its measured bottom edge padding. An extra
        // scroll-content tail would move the final row above a one-row viewport.
        return 0;
    }

    /**
     * Small tail after the scrolled Home content. The dock is anchored in its
     * own bottom slot outside the ScrollView, so its height and bottom margin
     * must not be added to the scroll content a second time. Keeping only the
     * authored content tail lets the final scaled label row settle at the
     * viewport edge instead of scrolling above it at the terminal offset.
     */
    private int compactHomeScrollBottomPaddingDp() {
        return compactHomeContentBottomPaddingDp();
    }

    private int homeGridTopPaddingDp() {
        return ultraCompactLauncher() ? 12 : 18;
    }

    private int dockBottomMarginDp() {
        return ultraCompactLauncher() ? 12 : 16;
    }

    private int launcherIconDp() {
        if (ultraCompactLauncher()) {
            // Keep the 48dp tile target while giving scaled labels enough
            // vertical room before the Home-only dock begins. The first
            // layout uses the authored 40dp glyph; measured compact Home
            // replaces it only when the actual viewport cannot fit a full
            // row.
            return adaptiveCompactIconDp > 0 ? adaptiveCompactIconDp : 40;
        }
        if (compactLauncher()) {
            return currentWindowWidthDp() < 500f ? 50 : 56;
        }
        return displayHeightDp() < 520f ? 60 : 68;
    }

    private int launcherTileHeightDp() {
        return ultraCompactLauncher() ? 76
                : (compactLauncher() ? 82 : (displayHeightDp() < 520f ? 96 : 108));
    }

    private int launcherTileMinimumHeightPx() {
        if (ultraCompactLauncher()) {
            // The visual glyph adapts to the measured row budget, but the
            // clickable cell never falls below Android's 48dp target.
            return Math.max(dp(48), measuredLauncherTileHeightPx());
        }
        return dp(launcherTileHeightDp());
    }

    private float labelTextSizeSp() {
        // TextView applies Android's nonlinear accessibility scaling to this
        // sp value. Keep the base size modest; the measured label is allowed
        // to grow and the surrounding GridView can scroll at larger sizes.
        return compactLauncher() ? 11f : 12f;
    }

    private int launcherLabelColor() {
        // Home labels sit directly on the user wallpaper. Keep this canvas
        // legible in both dynamic themes; tonal text remains used by the
        // drawer and other contained surfaces.
        return Color.WHITE;
    }

    private int dockIconDp() {
        if (compactLauncher()) {
            return currentWindowWidthDp() < 480f ? 48 : 58;
        }
        return 64;
    }

    private int dockHeightDp() {
        return ultraCompactLauncher() ? 56
                : (compactLauncher() ? (currentWindowWidthDp() < 480f ? 60 : 70) : 78);
    }

    private int dockButtonCapacity() {
        float widthDp = currentWindowWidthDp();
        int slotDp = dockIconDp() + 6;
        int horizontalPaddingDp = 12;
        if (slotDp <= 0 || widthDp <= horizontalPaddingDp) {
            return 1;
        }
        return Math.max(1, (int) Math.floor((widthDp - horizontalPaddingDp) / slotDp));
    }

    /**
     * The compact Home puts GridView inside one enclosing ScrollView. The
     * enclosing parent owns vertical touch-slop arbitration while GridView
     * still owns app taps and long-press actions.
     */
    private final class HomeGridView extends GridView {
        HomeGridView(Context context) {
            super(context);
        }
    }

    /**
     * Lets the compact Home flow keep the platform ScrollView's normal
     * touch-slop arbitration. GridView children may ask their immediate
     * parent to disallow interception while handling a press; that request
     * must stop here, otherwise the outer Home surface never receives a
     * vertical swipe at large accessibility sizes.
     */
    private final class HomeScrollView extends ScrollView {
        HomeScrollView(Context context) {
            super(context);
        }

        @Override
        public void requestDisallowInterceptTouchEvent(boolean disallowIntercept) {
            if (compactHomeScrollable && disallowIntercept) {
                return;
            }
            super.requestDisallowInterceptTouchEvent(disallowIntercept);
        }

        /**
         * Trackpads and host pointer bridges deliver wheel/scroll gestures as
         * generic motion rather than touch events. Let the compact Home
         * consume that vertical axis explicitly so a second app row remains
         * reachable without adding a visible scrollbar or a guest navigation
         * gesture affordance.
         */
        @Override
        public boolean onGenericMotionEvent(android.view.MotionEvent event) {
            if (event != null
                    && event.getAction() == android.view.MotionEvent.ACTION_SCROLL
                    && (event.getSource() & InputDevice.SOURCE_CLASS_POINTER) != 0) {
                float delta = event.getAxisValue(android.view.MotionEvent.AXIS_VSCROLL);
                if (!Float.isNaN(delta) && !Float.isInfinite(delta)
                        && Math.abs(delta) > 0.001f && getChildCount() > 0) {
                    View child = getChildAt(0);
                    int viewport = Math.max(0,
                            getHeight() - getPaddingTop() - getPaddingBottom());
                    int range = Math.max(0, child.getHeight() - viewport);
                    int target = Math.max(0, Math.min(range,
                            getScrollY() - Math.round(delta * dp(32))));
                    if (target != getScrollY()) {
                        scrollTo(getScrollX(), target);
                        return true;
                    }
                }
            }
            return super.onGenericMotionEvent(event);
        }
    }

    private GradientDrawable verticalGradient(int topColor, int bottomColor) {
        return new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                new int[] {topColor, bottomColor});
    }

    private static final class AppEntry {
        final String packageName;
        final String label;
        final Intent launchIntent;
        final int rank;
        final int productIconKind;

        AppEntry(String packageName, String label, Intent launchIntent,
                int rank, int productIconKind) {
            this.packageName = packageName;
            this.label = label;
            this.launchIntent = launchIntent;
            this.rank = rank;
            this.productIconKind = productIconKind;
        }
    }

    /**
     * Keeps compact launcher text readable without changing the semantic app
     * name used for filtering, sorting, or accessibility descriptions.
     */
    private String launcherDisplayLabel(AppEntry app) {
        if (app == null) {
            return "";
        }
        if (PLAY_STORE_PACKAGE.equals(app.packageName)) {
            return "Play Store";
        }
        if (ROOT_MANAGER_PACKAGE.equals(app.packageName)) {
            return "Root";
        }
        if (BROWSER_PACKAGE.equals(app.packageName)) {
            // The package/application label remains "MeoMeo Browser" for
            // search, sorting, and accessibility. The shorter visual caption
            // keeps the product browser readable in a large-font compact cell.
            return "Browser";
        }
        return app.label;
    }

    private final class AppsAdapter extends BaseAdapter {
        private final Context context;

        AppsAdapter(Context context) {
            this.context = context;
        }

        @Override
        public int getCount() {
            return visibleApps.size();
        }

        @Override
        public Object getItem(int position) {
            return visibleApps.get(position);
        }

        @Override
        public long getItemId(int position) {
            return position;
        }

        @Override
        public View getView(int position, View convertView, ViewGroup parent) {
            boolean drawerSurface = parent == drawerGrid;
            qaDiagnostics.countAdapterGetView(drawerSurface ? "drawer" : "home");
            AppTileHolder holder;
            LinearLayout tile;
            if (convertView instanceof LinearLayout
                    && convertView.getTag() instanceof AppTileHolder) {
                tile = (LinearLayout) convertView;
                holder = (AppTileHolder) convertView.getTag();
            } else {
                tile = new LinearLayout(context);
                tile.setOrientation(LinearLayout.VERTICAL);
                tile.setGravity(Gravity.CENTER_HORIZONTAL);
                int tileHorizontalPadding = ultraCompactLauncher() ? 2 : 4;
                int tileVerticalPadding = ultraCompactLauncher() ? 1 : 3;
                tile.setPadding(dp(tileHorizontalPadding), dp(tileVerticalPadding),
                        dp(tileHorizontalPadding), dp(tileVerticalPadding));
                tile.setMinimumHeight(launcherTileMinimumHeightPx());
                tile.setBackgroundColor(Color.TRANSPARENT);
                tile.setForeground(tileFeedback());
                tile.setFocusable(true);
                tile.setClickable(true);

                ImageView image = new ImageView(context);
                image.setScaleType(ImageView.ScaleType.FIT_CENTER);
                image.setContentDescription("App icon");
                tile.addView(image, new LinearLayout.LayoutParams(
                        dp(launcherIconDp()), dp(launcherIconDp())));

                TextView text = label("", labelTextSizeSp(),
                        drawerSurface ? onSurfaceColor : launcherLabelColor());
                text.setGravity(Gravity.CENTER);
                // Keep the platform's font padding. At fontScale 2 the
                // ascent/descent can exceed the nominal line box; removing
                // the padding is what makes labels look clipped or collide.
                text.setIncludeFontPadding(true);
                text.setShadowLayer(drawerSurface ? 0 : dp(2), 0,
                        drawerSurface ? 0 : dp(1),
                        drawerSurface ? Color.TRANSPARENT : Color.BLACK);
                text.setMaxLines(LAUNCHER_LABEL_MAX_LINES);
                text.setEllipsize(android.text.TextUtils.TruncateAt.END);
                text.setBreakStrategy(Layout.BREAK_STRATEGY_HIGH_QUALITY);
                text.setHyphenationFrequency(Layout.HYPHENATION_FREQUENCY_NONE);
                // Let TextView measure its actual scaled font metrics. Android
                // 14+ uses nonlinear font scaling, so multiplying a dp height
                // by Configuration.fontScale would clip or over-allocate at
                // accessibility sizes. The GridView remains scrollable when
                // a label needs the extra line height.
                LinearLayout.LayoutParams textParams = new LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
                textParams.topMargin = dp(ultraCompactLauncher() ? 1 : 3);
                tile.addView(text, textParams);

                holder = new AppTileHolder(image, text);
                tile.setTag(holder);
            }

            // GridView can recycle a Home tile into the drawer (and vice
            // versa), and configuration changes rebuild the bounds without
            // necessarily discarding every child. Refresh the geometry on
            // every bind so the compact accessibility policy is real rather
            // than dependent on which recycled view happened to be first.
            int tileHorizontalPadding = ultraCompactLauncher() ? 2 : 4;
            int tileVerticalPadding = ultraCompactLauncher() ? 1 : 3;
            tile.setPadding(dp(tileHorizontalPadding), dp(tileVerticalPadding),
                    dp(tileHorizontalPadding), dp(tileVerticalPadding));
            tile.setMinimumHeight(launcherTileMinimumHeightPx());
            ViewGroup.LayoutParams imageParams = holder.image.getLayoutParams();
            if (imageParams != null) {
                imageParams.width = dp(launcherIconDp());
                imageParams.height = dp(launcherIconDp());
                holder.image.setLayoutParams(imageParams);
            }
            holder.text.setTextSize(labelTextSizeSp());
            String visibleLabel = launcherDisplayLabel(visibleApps.get(position));
            // A single-word app name cannot be made more readable by
            // breaking it in the middle ("Settin gs" at high font scales).
            // Keep the complete semantic name in contentDescription and use
            // one-line ellipsis for the visual label; names with spaces still
            // receive the normal two-line word-level layout.
            holder.text.setMaxLines(hasWordBoundary(visibleLabel)
                    ? LAUNCHER_LABEL_MAX_LINES : 1);
            holder.text.setBreakStrategy(Layout.BREAK_STRATEGY_HIGH_QUALITY);
            holder.text.setHyphenationFrequency(Layout.HYPHENATION_FREQUENCY_NONE);
            ViewGroup.LayoutParams textParams = holder.text.getLayoutParams();
            if (textParams instanceof LinearLayout.LayoutParams) {
                ((LinearLayout.LayoutParams) textParams).topMargin =
                        dp(ultraCompactLauncher() ? 1 : 3);
                holder.text.setLayoutParams(textParams);
            }

            AppEntry app = visibleApps.get(position);
            visibleLabel = launcherDisplayLabel(app);
            holder.image.setImageDrawable(appIcon(app));
            holder.image.setContentDescription(app.label + " icon");
            holder.text.setTextColor(drawerSurface ? onSurfaceColor : launcherLabelColor());
            holder.text.setShadowLayer(drawerSurface ? 0 : dp(2), 0,
                    drawerSurface ? 0 : dp(1),
                    drawerSurface ? Color.TRANSPARENT : Color.BLACK);
            holder.text.setText(visibleLabel);
            holder.text.setContentDescription(app.label);
            tile.setContentDescription("Open " + app.label);
            tile.setOnClickListener(view -> launch(app.launchIntent, holder.image));
            bindAppLongPress(tile, app, holder.image);
            return tile;
        }
    }

    private boolean hasWordBoundary(String label) {
        if (label == null) {
            return false;
        }
        for (int index = 0; index < label.length(); index++) {
            if (Character.isWhitespace(label.charAt(index))) {
                return true;
            }
        }
        return false;
    }

    private static final class AppTileHolder {
        final ImageView image;
        final TextView text;

        AppTileHolder(ImageView image, TextView text) {
            this.image = image;
            this.text = text;
        }
    }

    /**
     * A small, cached GPU material for fixed HOME chrome.
     *
     * Android's RenderNode records the existing WallpaperManager drawable into
     * a hardware display list, then applies an in-window RenderEffect blur when
     * the platform allows it. This is deliberately limited to the search pill
     * and favorites dock: it does not read pixels back to the CPU, allocate a
     * per-frame bitmap, blur the app drawer, or pretend to implement Apple's
     * optical refraction. A software canvas, power-save mode, the global
     * disable_window_blurs switch, or high-contrast text mode uses an opaque
     * tonal fallback and keeps all controls readable.
     */
    private final class WallpaperFrostedChromeView extends View {
        private static final long MAX_FROSTED_NODE_PIXELS = 2_000_000L;
        private final WallpaperBackdropDrawable wallpaperBackdrop;
        private final RenderNode wallpaperNode;
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Path clipPath = new Path();
        private final Path edgePath = new Path();
        private final RectF bounds = new RectF();
        private final RectF edgeBounds = new RectF();
        private final float cornerRadiusPx;
        private final float blurRadiusPx;
        private final int blurPaddingPx;
        private int fallbackColor;
        private int overlayColor;
        private int edgeColor;
        private boolean effectEnabled;
        private boolean opaqueFallback;
        private boolean recordingDirty = true;
        private boolean recordingFailed;
        private boolean recordingBudgetExceeded;
        private int recordedRootWidth = -1;
        private int recordedRootHeight = -1;
        private int recordedLeft = Integer.MIN_VALUE;
        private int recordedTop = Integer.MIN_VALUE;

        WallpaperFrostedChromeView(Drawable wallpaper, int fallbackColor,
                int overlayColor, int edgeColor, int radiusPx) {
            super(MainActivity.this);
            this.fallbackColor = fallbackColor;
            this.overlayColor = overlayColor;
            this.edgeColor = edgeColor;
            cornerRadiusPx = Math.max(0, radiusPx);
            blurRadiusPx = Math.max(dp(12), dp(18));
            // Three blur radii leave enough source pixels around the visible
            // edge that CLAMP does not turn the rounded material border into a
            // visibly repeated strip of wallpaper.
            long padding = (long) Math.ceil((double) blurRadiusPx * 3.0d);
            blurPaddingPx = (int) Math.min(Integer.MAX_VALUE,
                    Math.max(1L, padding));
            Drawable sourceCopy = wallpaper;
            if (wallpaper != null && wallpaper.getConstantState() != null) {
                try {
                    sourceCopy = wallpaper.getConstantState().newDrawable(getResources());
                } catch (RuntimeException ignored) {
                    // The original Drawable is still safe for a one-off
                    // display-list record when no ConstantState is exposed.
                }
            }
            wallpaperBackdrop = new WallpaperBackdropDrawable(sourceCopy,
                    fallbackColor);
            wallpaperNode = Build.VERSION.SDK_INT >= 29
                    ? new RenderNode("MeoMeoHome.wallpaperFrost") : null;
            setWillNotDraw(false);
        }

        @Override
        protected void onAttachedToWindow() {
            super.onAttachedToWindow();
            refreshEffectMode(opaqueSurfaces);
        }

        @Override
        protected void onDetachedFromWindow() {
            // A display list can retain a GPU reference to the wallpaper
            // Drawable after the launcher leaves the window. Drop it before
            // the view becomes unreachable so a configuration/task switch
            // does not retain the guest wallpaper until a later GC cycle.
            if (Build.VERSION.SDK_INT >= 31 && wallpaperNode != null) {
                wallpaperNode.setRenderEffect(null);
            }
            if (wallpaperNode != null) {
                wallpaperNode.discardDisplayList();
            }
            effectEnabled = false;
            recordingDirty = true;
            recordingFailed = false;
            recordingBudgetExceeded = false;
            recordedRootWidth = -1;
            recordedRootHeight = -1;
            recordedLeft = Integer.MIN_VALUE;
            recordedTop = Integer.MIN_VALUE;
            qaDiagnostics.countFrostedDirty(qaTarget(), "detach");
            super.onDetachedFromWindow();
        }

        void setColors(int fallbackColor, int overlayColor, int edgeColor) {
            boolean changed = this.fallbackColor != fallbackColor
                    || this.overlayColor != overlayColor
                    || this.edgeColor != edgeColor;
            this.fallbackColor = fallbackColor;
            this.overlayColor = overlayColor;
            this.edgeColor = edgeColor;
            qaDiagnostics.countFrostedColors(qaTarget(), changed);
            if (changed) {
                invalidate();
            }
        }

        void refreshEffectMode(boolean highContrast) {
            boolean newOpaqueFallback = highContrast;
            boolean newEffectEnabled = !newOpaqueFallback && canUseWallpaperEffect();
            boolean changed = opaqueFallback != newOpaqueFallback
                    || effectEnabled != newEffectEnabled;
            boolean retryTransientRecording = recordingFailed && !recordingBudgetExceeded;
            qaDiagnostics.countFrostedEffectRefresh(qaTarget(), changed || retryTransientRecording);
            opaqueFallback = newOpaqueFallback;
            effectEnabled = newEffectEnabled;
            if (Build.VERSION.SDK_INT >= 31 && wallpaperNode != null && !effectEnabled) {
                wallpaperNode.setRenderEffect(null);
            }
            if (changed || retryTransientRecording) {
                markRecordingDirty(changed ? "effect_change" : "retry");
            } else {
                invalidate();
            }
        }

        private String qaTarget() {
            if (this == frostedFavoriteDock) {
                return "favorite_dock";
            }
            if (this == frostedSearchPill) {
                return "search_pill";
            }
            return "other";
        }

        private boolean canUseWallpaperEffect() {
            if (Build.VERSION.SDK_INT < 31) {
                return false;
            }
            if (!crossWindowBlurEnabled) {
                return false;
            }
            try {
                PowerManager power = (PowerManager) getSystemService(
                        Context.POWER_SERVICE);
                if (power != null && power.isPowerSaveMode()) {
                    return false;
                }
            } catch (RuntimeException ignored) {
                // Continue with the platform capability checks below.
            }
            // This global is the Android user/developer switch used by the
            // platform to disable expensive blur effects. It is intentionally
            // read-only here; HOME never changes a device-wide preference.
            try {
                if (Settings.Global.getInt(getContentResolver(),
                        "disable_window_blurs", 0) != 0) {
                    return false;
                }
            } catch (RuntimeException ignored) {
                // Missing/blocked settings are treated as enabled; the
                // hardware canvas and RenderEffect call below remain guarded.
            }
            return wallpaperNode != null;
        }

        private void markRecordingDirty(String reason) {
            qaDiagnostics.countFrostedDirty(qaTarget(), reason);
            recordingDirty = true;
            recordingFailed = false;
            recordingBudgetExceeded = false;
            recordedRootWidth = -1;
            recordedRootHeight = -1;
            recordedLeft = Integer.MIN_VALUE;
            recordedTop = Integer.MIN_VALUE;
            if (wallpaperNode != null) {
                wallpaperNode.discardDisplayList();
            }
            invalidate();
        }

        /**
         * Finds the HOME content surface that owns the wallpaper drawable.
         * Compact Home places the controls below a ScrollView, so the direct
         * parent is only the local slot and cannot provide the wallpaper's
         * full coordinate space.
         */
        private View wallpaperRoot() {
            View current = this;
            while (current != null) {
                if (current.getBackground() instanceof WallpaperBackdropDrawable) {
                    return current;
                }
                Object parent = current.getParent();
                current = parent instanceof View ? (View) parent : null;
            }
            Object parent = getParent();
            return parent instanceof View ? (View) parent : null;
        }

        private int[] positionIn(View ancestor) {
            int x = 0;
            int y = 0;
            View current = this;
            while (current != null && current != ancestor) {
                x += current.getLeft();
                y += current.getTop();
                Object parent = current.getParent();
                if (!(parent instanceof View)) {
                    return new int[] {getLeft(), getTop()};
                }
                View parentView = (View) parent;
                x -= parentView.getScrollX();
                y -= parentView.getScrollY();
                current = parentView;
            }
            return new int[] {x, y};
        }

        @Override
        protected void onSizeChanged(int width, int height, int oldWidth, int oldHeight) {
            super.onSizeChanged(width, height, oldWidth, oldHeight);
            qaDiagnostics.countFrostedSizeChanged(qaTarget());
            bounds.set(0, 0, width, height);
            MeoMeoCornerPath.addContinuousRoundRect(
                    clipPath, bounds, cornerRadiusPx);
            markRecordingDirty("size_change");
        }

        @Override
        protected void onLayout(boolean changed, int left, int top,
                int right, int bottom) {
            super.onLayout(changed, left, top, right, bottom);
            qaDiagnostics.countFrostedLayout(qaTarget(), changed);
            if (changed) {
                markRecordingDirty("layout_change");
            }
        }

        private boolean recordWallpaperBackdrop() {
            String target = qaTarget();
            qaDiagnostics.countFrostedRecord(target, "attempt");
            if (!effectEnabled || wallpaperNode == null
                    || recordingFailed || recordingBudgetExceeded
                    || getWidth() <= 0 || getHeight() <= 0) {
                qaDiagnostics.countFrostedRecord(target, "skip");
                return false;
            }
            View parent = wallpaperRoot();
            int rootWidth = parent == null ? 0 : parent.getWidth();
            int rootHeight = parent == null ? 0 : parent.getHeight();
            if (rootWidth <= 0 || rootHeight <= 0) {
                qaDiagnostics.countFrostedRecord(target, "no_root_size");
                return false;
            }
            int[] position = positionIn(parent);
            int left = position[0];
            int top = position[1];
            long nodeWidthLong = (long) getWidth() + 2L * blurPaddingPx;
            long nodeHeightLong = (long) getHeight() + 2L * blurPaddingPx;
            // Keep the GPU display list bounded even when a future device
            // reports an unusually large density or a wide dock. A large
            // padded node falls back to the opaque tonal material instead of
            // allocating an unbounded intermediate surface.
            if (nodeWidthLong <= 0 || nodeHeightLong <= 0
                    || nodeWidthLong > Integer.MAX_VALUE
                    || nodeHeightLong > Integer.MAX_VALUE
                    || nodeWidthLong > MAX_FROSTED_NODE_PIXELS
                    || nodeHeightLong > MAX_FROSTED_NODE_PIXELS
                    || nodeWidthLong * nodeHeightLong > MAX_FROSTED_NODE_PIXELS) {
                recordingBudgetExceeded = true;
                qaDiagnostics.countFrostedRecord(target, "budget");
                return false;
            }
            int nodeWidth = (int) nodeWidthLong;
            int nodeHeight = (int) nodeHeightLong;
            if (!recordingDirty && wallpaperNode.hasDisplayList()
                    && rootWidth == recordedRootWidth && rootHeight == recordedRootHeight
                    && left == recordedLeft && top == recordedTop) {
                qaDiagnostics.countFrostedRecord(target, "cache_hit");
                return true;
            }

            boolean recordingEnded = false;
            try {
                // The node is larger than the view and is positioned just
                // outside it. onDraw clips the padded result back to the
                // rounded control bounds after the blur is applied.
                wallpaperNode.setPosition(-blurPaddingPx, -blurPaddingPx,
                        getWidth() + blurPaddingPx, getHeight() + blurPaddingPx);
                RecordingCanvas recording = wallpaperNode.beginRecording(
                        nodeWidth, nodeHeight);
                recording.save();
                // The backdrop uses the same center-crop math as the root
                // WallpaperBackdropDrawable. Translating by this view's
                // actual FrameLayout position samples a padded rectangle
                // around the control; no screenshot or CPU copy is made.
                recording.translate(blurPaddingPx - left, blurPaddingPx - top);
                wallpaperBackdrop.setBounds(0, 0, rootWidth, rootHeight);
                wallpaperBackdrop.draw(recording);
                recording.restore();
                wallpaperNode.endRecording();
                recordingEnded = true;
                wallpaperNode.setRenderEffect(RenderEffect.createBlurEffect(
                        blurRadiusPx, blurRadiusPx, Shader.TileMode.CLAMP));
                recordedRootWidth = rootWidth;
                recordedRootHeight = rootHeight;
                recordedLeft = left;
                recordedTop = top;
                recordingDirty = false;
                qaDiagnostics.countFrostedRecord(target, "recorded");
                return true;
            } catch (RuntimeException ignored) {
                if (!recordingEnded) {
                    try {
                        wallpaperNode.endRecording();
                    } catch (RuntimeException ignoredEnd) {
                        // The display list is discarded below.
                    }
                }
                wallpaperNode.discardDisplayList();
                recordingFailed = true;
                qaDiagnostics.countFrostedRecord(target, "failed");
                return false;
            }
        }

        @Override
        protected void onDraw(Canvas canvas) {
            super.onDraw(canvas);
            qaDiagnostics.countFrostedDraw(qaTarget());
            boolean drewWallpaper = canvas.isHardwareAccelerated()
                    && !opaqueFallback && recordWallpaperBackdrop();
            canvas.save();
            canvas.clipPath(clipPath);
            if (drewWallpaper) {
                canvas.drawRenderNode(wallpaperNode);
                paint.setStyle(Paint.Style.FILL);
                paint.setColor(overlayColor);
                canvas.drawPath(clipPath, paint);
            } else {
                paint.setStyle(Paint.Style.FILL);
                paint.setColor(fallbackColor);
                canvas.drawPath(clipPath, paint);
            }
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeWidth(Math.max(1f, getResources().getDisplayMetrics().density));
            paint.setColor(edgeColor);
            float inset = paint.getStrokeWidth() / 2f;
            edgeBounds.set(bounds.left + inset, bounds.top + inset,
                    bounds.right - inset, bounds.bottom - inset);
            MeoMeoCornerPath.addContinuousRoundRect(
                    edgePath, edgeBounds, Math.max(0, cornerRadiusPx - inset));
            canvas.drawPath(edgePath, paint);
            paint.setStyle(Paint.Style.FILL);
            canvas.restore();
        }
    }

    /**
     * Draws the WallpaperManager drawable as a center-cropped full-bleed
     * surface. The source is never edited or resampled into a new asset; only
     * the display bounds are chosen so portrait photographs also look correct
     * on the rectangular guest display.
     */
    private static final class WallpaperBackdropDrawable extends Drawable {
        private final Drawable source;
        private final Paint fallbackPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final RectF sourceBounds = new RectF();
        private final int fallbackColor;

        WallpaperBackdropDrawable(Drawable source, int fallbackColor) {
            this.source = source;
            this.fallbackColor = fallbackColor;
        }

        @Override
        public void draw(Canvas canvas) {
            Rect bounds = getBounds();
            if (source == null || bounds.width() <= 0 || bounds.height() <= 0) {
                fallbackPaint.setColor(fallbackColor);
                canvas.drawRect(bounds, fallbackPaint);
                return;
            }
            int intrinsicWidth = source.getIntrinsicWidth();
            int intrinsicHeight = source.getIntrinsicHeight();
            if (intrinsicWidth <= 0 || intrinsicHeight <= 0) {
                source.setBounds(bounds);
                source.draw(canvas);
                return;
            }
            float scale = Math.max(
                    bounds.width() / (float) intrinsicWidth,
                    bounds.height() / (float) intrinsicHeight);
            float width = intrinsicWidth * scale;
            float height = intrinsicHeight * scale;
            float left = bounds.left + (bounds.width() - width) / 2f;
            float top = bounds.top + (bounds.height() - height) / 2f;
            sourceBounds.set(left, top, left + width, top + height);
            source.setBounds(Math.round(sourceBounds.left), Math.round(sourceBounds.top),
                    Math.round(sourceBounds.right), Math.round(sourceBounds.bottom));
            canvas.save();
            canvas.clipRect(bounds);
            source.draw(canvas);
            canvas.restore();
        }

        @Override public void setAlpha(int alpha) {
            if (source != null) source.setAlpha(alpha);
        }

        @Override public void setColorFilter(ColorFilter filter) {
            if (source != null) source.setColorFilter(filter);
        }

        @Override public int getOpacity() { return PixelFormat.OPAQUE; }
    }

    /**
     * Shared fallback surface for legacy package icons. Adaptive icons are
     * passed through unchanged so Android owns their mask and safe zone. A
     * legacy drawable receives one neutral dynamic surface and a small inset,
     * avoiding a second arbitrary icon pack or a nested mask.
     */
    private static final class IconTileDrawable extends Drawable {
        private final Drawable source;
        private final float sourceInsetFraction;
        private final RectF rect = new RectF();
        private final Path containerPath = new Path();
        private final MeoMeoContinuousCornerDrawable container;

        IconTileDrawable(Drawable source, int backgroundColor, float sourceInsetFraction) {
            this.source = source;
            this.sourceInsetFraction = sourceInsetFraction;
            container = MeoMeoContinuousCornerDrawable.create(
                    backgroundColor, 0f, Color.TRANSPARENT, 0f);
        }

        @Override
        public void draw(Canvas canvas) {
            float width = getBounds().width();
            float height = getBounds().height();
            float size = Math.min(width, height);
            float left = getBounds().left + (width - size) / 2f;
            float top = getBounds().top + (height - size) / 2f;
            rect.set(left, top, left + size, top + size);
            container.setBounds(Math.round(rect.left), Math.round(rect.top),
                    Math.round(rect.right), Math.round(rect.bottom));
            container.setRadiusPx(size * 0.22f);
            containerPath.set(container.copyPath());
            float inset = size * sourceInsetFraction;
            canvas.save();
            container.draw(canvas);
            if (source != null) {
                canvas.clipPath(containerPath);
                source.setBounds(
                        Math.round(left + inset), Math.round(top + inset),
                        Math.round(left + size - inset), Math.round(top + size - inset));
                source.draw(canvas);
            }
            canvas.restore();
        }

        @Override public void setAlpha(int alpha) {
            container.setAlpha(alpha);
            if (source != null) {
                source.setAlpha(alpha);
            }
        }

        @Override public void setColorFilter(ColorFilter filter) {
            container.setColorFilter(filter);
            if (source != null) {
                source.setColorFilter(filter);
            }
        }

        @Override public int getOpacity() { return PixelFormat.TRANSLUCENT; }
        @Override public int getIntrinsicWidth() { return 70; }
        @Override public int getIntrinsicHeight() { return 70; }
    }

}
