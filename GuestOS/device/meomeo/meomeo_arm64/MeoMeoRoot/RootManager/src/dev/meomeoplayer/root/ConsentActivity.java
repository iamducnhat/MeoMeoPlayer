// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.root;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Insets;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.RippleDrawable;
import android.graphics.drawable.StateListDrawable;
import android.os.Bundle;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.graphics.Color;
import android.graphics.Typeface;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowMetrics;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.ExecutorService;

import dev.meomeoplayer.ui.MeoMeoContinuousCornerDrawable;
import dev.meomeoplayer.ui.MeoMeoDensity;
import dev.meomeoplayer.ui.MeoMeoDesignTokens;
import java.util.concurrent.Executors;

/** Native Allow/Deny prompt for one waiting app UID. */
public final class ConsentActivity extends Activity {
    public static final String EXTRA_REQUEST_ID =
            "dev.meomeoplayer.root.extra.REQUEST_ID";

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    /**
     * The daemon bounds a pending request at 45 seconds.  The service sends
     * an immediate same-package signal when it observes that slot disappear;
     * this bounded reconciliation is a fail-closed fallback for a missed
     * broadcast or a service restart.  It is one poll per request window,
     * rather than a tight su-fork loop.
     */
    private static final long STALE_CHECK_DELAY_MS = 50_000L;
    private static final long STALE_CHECK_RETRY_MS = 5_000L;
    private AlertDialog dialog;
    /**
     * The caller details live in a bounded scroll container and the decision
     * controls live in a fixed native footer. A platform AlertDialog button
     * bar is outside that controlled layout and can clip either the caller or
     * its actions when a window is only a few hundred logical dp tall at large
     * font scale.
     */
    private Button denyButton;
    private Button allowOnceButton;
    private Button alwaysAllowButton;
    private ConsentScrollView consentScroll;
    private LinearLayout consentShell;
    private boolean decisionSubmitted;
    private boolean destroyed;
    private boolean receiverRegistered;
    private boolean reconciliationInFlight;
    private long displayedRequestId;

    private final BroadcastReceiver consentSlotReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            if (destroyed || displayedRequestId == 0L || intent == null) return;
            if (!RootConsentService.ACTION_CONSENT_SLOT_CLEARED.equals(intent.getAction())) {
                return;
            }
            long clearedRequestId = intent.getLongExtra(
                    RootConsentService.EXTRA_CLEARED_REQUEST_ID, 0L);
            if (clearedRequestId == displayedRequestId) {
                reconcileDisplayedRequest(displayedRequestId);
            }
        }
    };

    private final Runnable staleRequestCheck = new Runnable() {
        @Override
        public void run() {
            if (destroyed || displayedRequestId == 0L) return;
            reconcileDisplayedRequest(displayedRequestId);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        RootConsentService.cancelRequestNotification(this);
    }

    @Override
    protected void onStart() {
        super.onStart();
        registerConsentSlotReceiver();
        // A notification tap or a missed same-package broadcast can resume
        // this activity after the slot has already been cleared. Re-query the
        // authenticated daemon record before showing or retaining a dialog.
        requestCurrentConsent();
    }

    @Override
    protected void onStop() {
        unregisterConsentSlotReceiver();
        super.onStop();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        // The daemon exposes one pending slot. If the old caller disappeared
        // and a new caller replaced it, CLEAR_TOP can deliver the launch here
        // instead of constructing another Activity. Drop the old dialog and
        // re-query the authenticated slot; never reuse its UID or request ID.
        if (dialog != null) {
            dialog.dismiss();
            dialog = null;
        }
        cancelStaleRequestCheck();
        displayedRequestId = 0L;
        decisionSubmitted = false;
        requestCurrentConsent();
    }

    @Override
    protected void onDestroy() {
        destroyed = true;
        cancelStaleRequestCheck();
        unregisterConsentSlotReceiver();
        executor.shutdownNow();
        if (dialog != null && dialog.isShowing()) dialog.dismiss();
        super.onDestroy();
    }

    private void requestCurrentConsent() {
        executor.execute(new Runnable() {
            @Override
            public void run() {
                RootConsentProtocol.Pending pending = RootConsentProtocol.poll(ConsentActivity.this);
                Caller caller = pending == null ? null : resolveCaller(pending);
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        if (destroyed) return;
                        if (pending == null || caller == null) {
                            finish();
                            return;
                        }
                        showDialog(pending, caller);
                    }
                });
            }
        });
    }

    private Caller resolveCaller(RootConsentProtocol.Pending pending) {
        PackageManager packageManager = getPackageManager();
        String[] packages;
        try {
            packages = packageManager.getPackagesForUid(pending.uid);
        } catch (RuntimeException error) {
            return null;
        }
        List<String> labels = new ArrayList<>();
        List<String> packageNames = new ArrayList<>();
        if (packages != null) {
            for (String packageName : packages) {
                if (packageName == null || packageName.isEmpty()) continue;
                packageNames.add(packageName);
                try {
                    ApplicationInfo info = packageManager.getApplicationInfo(packageName, 0);
                    CharSequence label = info.loadLabel(packageManager);
                    labels.add(label == null || label.length() == 0
                            ? packageName : label.toString());
                } catch (PackageManager.NameNotFoundException ignored) {
                    labels.add(packageName);
                } catch (RuntimeException error) {
                    labels.add(packageName);
                }
            }
        }
        if (labels.isEmpty()) return null;
        Collections.sort(labels, String.CASE_INSENSITIVE_ORDER);
        Collections.sort(packageNames, String.CASE_INSENSITIVE_ORDER);
        StringBuilder labelText = new StringBuilder();
        for (String label : labels) {
            if (labelText.length() > 0) labelText.append(", ");
            labelText.append(label);
        }
        StringBuilder packageText = new StringBuilder();
        for (String packageName : packageNames) {
            if (packageText.length() > 0) packageText.append(", ");
            packageText.append(packageName);
        }
        Drawable icon = null;
        try {
            icon = packageManager.getApplicationIcon(packageNames.get(0));
        } catch (PackageManager.NameNotFoundException ignored) {
            // The package can disappear between the UID lookup and icon load.
        } catch (RuntimeException ignored) {
            // A package can disappear or become inaccessible while resolving.
        }
        return new Caller(labelText.toString(), packageText.toString(), icon);
    }

    private void showDialog(RootConsentProtocol.Pending pending, Caller caller) {
        if (dialog != null && dialog.isShowing()) return;
        decisionSubmitted = false;
        displayedRequestId = pending.requestId;
        scheduleStaleRequestCheck(pending.requestId, STALE_CHECK_DELAY_MS);
        AlertDialog.Builder builder = new AlertDialog.Builder(this)
                .setView(buildConsentContent(pending, caller))
                .setOnCancelListener(new DialogInterface.OnCancelListener() {
                    @Override
                    public void onCancel(DialogInterface dialogInterface) {
                        submitDecision(pending, "deny");
                    }
                });
        dialog = builder.create();
        dialog.setCanceledOnTouchOutside(false);
        dialog.setOnShowListener(new DialogInterface.OnShowListener() {
            @Override
            public void onShow(DialogInterface ignored) {
                configureDialogWindow();
            }
        });
        dialog.show();
    }

    /**
     * AlertDialog supplies the native window semantics. The caller details
     * use a bounded native ScrollView and the decision controls are native
     * Buttons in a fixed footer. This keeps all three 48dp targets reachable
     * when a short window and large text would otherwise make a sibling
     * framework button panel or an all-in-one scroll surface unreliable.
     */
    private void configureDialogWindow() {
        if (dialog == null) return;
        Window window = dialog.getWindow();
        if (window == null) return;
        int backgroundId = getResources().getIdentifier(
                "meomeo_root_dialog_background", "drawable", getPackageName());
        if (backgroundId != 0) window.setBackgroundDrawableResource(backgroundId);
        window.setDimAmount(0.32f);
        window.addFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);

        WindowManager manager = getSystemService(WindowManager.class);
        if (manager != null) {
            WindowMetrics metrics = manager.getCurrentWindowMetrics();
            Insets insets = metrics.getWindowInsets().getInsetsIgnoringVisibility(
                    WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
            int availableWidth = metrics.getBounds().width() - insets.left - insets.right;
            int sideMargin = consentEdgeInset();
            int maxWidth = dp(520);
            int width = Math.min(maxWidth, availableWidth - sideMargin * 2);
            int availableHeight = metrics.getBounds().height() - insets.top - insets.bottom;
            boolean shortWindow = availableHeight < dp(560);
            // The title now lives inside the custom scroll view, so the old
            // external-title reservation would leave a large blank tail in
            // short portrait windows. Reserve only the dialog edge inset;
            // the scroll view owns the complete title/caller/action surface.
            int contentHeight = Math.max(dp(1), availableHeight - dp(16));
            if (consentScroll != null) consentScroll.setMaxHeight(contentHeight);
            if (consentShell != null) {
                consentShell.setMinimumHeight(
                        isShortLandscapeConsentLayout() ? contentHeight : 0);
            }
            if (width > 0) {
                if (shortWindow) {
                    // Keep a small edge margin while respecting a genuinely
                    // short logical viewport (for example 225x400dp at
                    // portrait DPI 640/font scale 2).
                    int height = availableHeight - dp(16);
                    if (height > 0) {
                        window.setLayout(width, height);
                    } else {
                        window.setLayout(width, WindowManager.LayoutParams.WRAP_CONTENT);
                    }
                } else {
                    window.setLayout(width, WindowManager.LayoutParams.WRAP_CONTENT);
                }
            }
        }
        window.setGravity(Gravity.CENTER);
        window.setElevation(dp(8));
        // Some platform themes still inflate an empty button panel even when
        // no builder actions were supplied. Keep it out of the measured
        // content so it cannot consume the short-window action viewport.
        int buttonPanelId = getResources().getIdentifier("buttonPanel", "id", "android");
        View panel = buttonPanelId == 0 ? null : dialog.findViewById(buttonPanelId);
        if (panel != null) panel.setVisibility(View.GONE);
        window.getDecorView().requestLayout();
    }

    private boolean shouldStackButtons() {
        float fontScale = getResources().getConfiguration().fontScale;
        WindowManager manager = getSystemService(WindowManager.class);
        if (manager == null) return fontScale >= 1.7f;
        WindowMetrics metrics = manager.getCurrentWindowMetrics();
        int width = metrics.getBounds().width();
        Insets insets = metrics.getWindowInsets().getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
        width -= insets.left + insets.right;
        float density = getResources().getDisplayMetrics().density;
        float widthDp = density <= 0f ? width : width / density;
        return fontScale >= 1.7f || widthDp < 420f;
    }

    /**
     * Builds the decision details as ordinary Android views so the caller
     * identity remains readable with large text, keyboard focus, and RTL.
     * The daemon still owns the decision; this view only presents its pending
     * request and never trusts activity extras for identity.
     */
    private View buildConsentContent(RootConsentProtocol.Pending pending, Caller caller) {
        ConsentScrollView scroll = new ConsentScrollView(this);
        consentScroll = scroll;
        scroll.setFillViewport(true);
        scroll.setClipToPadding(false);
        scroll.setFocusable(true);
        scroll.setFocusableInTouchMode(true);

        boolean compact = isCompactConsentLayout();
        boolean shortLandscape = isShortLandscapeConsentLayout();
        int edgeInset = consentEdgeInset();

        LinearLayout shell = new LinearLayout(this);
        consentShell = shell;
        shell.setOrientation(shortLandscape
                ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL);
        if (compact) {
            // Compact layouts keep the spoken context as the native pane
            // title while omitting a duplicate visible heading that would
            // otherwise consume the small details viewport.
            shell.setAccessibilityPaneTitle("Root access request");
        }

        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPaddingRelative(edgeInset, 0, edgeInset, dp(compact ? 4 : 8));
        scroll.addView(content, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        if (shortLandscape) {
            shell.addView(scroll, new LinearLayout.LayoutParams(
                    0, ViewGroup.LayoutParams.MATCH_PARENT, 1f));
        } else {
            shell.addView(scroll, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
        }

        // Keep the regular title in the same bounded scroll surface as the
        // caller and explanation. The platform AlertDialog title panel is a
        // sibling of the custom ScrollView and can ellipsize a long title at
        // large font scales before the user can scroll to it. Compact panes
        // expose the same context through accessibilityPaneTitle instead.
        if (!compact) {
            TextView title = text("Root access request", 20,
                    color(android.R.attr.textColorPrimary, Color.WHITE));
            title.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
            title.setSingleLine(false);
            title.setMaxLines(Integer.MAX_VALUE);
            title.setEllipsize(null);
            title.setHorizontallyScrolling(false);
            title.setContentDescription("Root access request");
            title.setAccessibilityHeading(true);
            title.setPaddingRelative(0, dp(4), 0, dp(16));
            content.addView(title, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        }

        boolean stackIdentity = shouldStackIdentity();
        LinearLayout identity = new LinearLayout(this);
        identity.setOrientation(stackIdentity
                ? LinearLayout.VERTICAL : LinearLayout.HORIZONTAL);
        identity.setGravity(stackIdentity ? Gravity.START : Gravity.CENTER_VERTICAL);
        identity.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        if (caller.icon != null) {
            ImageView icon = new ImageView(this);
            icon.setImageDrawable(caller.icon);
            icon.setScaleType(ImageView.ScaleType.CENTER_INSIDE);
            icon.setContentDescription("Icon for " + caller.label);
            int iconSize = dp(compact ? 48 : 56);
            LinearLayout.LayoutParams iconParams = new LinearLayout.LayoutParams(iconSize, iconSize);
            if (stackIdentity) {
                iconParams.gravity = Gravity.CENTER_HORIZONTAL;
                iconParams.bottomMargin = dp(compact ? 8 : 12);
            } else {
                iconParams.setMarginEnd(dp(16));
            }
            identity.addView(icon, iconParams);
        }

        LinearLayout callerCopy = new LinearLayout(this);
        callerCopy.setOrientation(LinearLayout.VERTICAL);
        callerCopy.setLayoutParams(stackIdentity
                ? new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT)
                : new LinearLayout.LayoutParams(0,
                        ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        TextView callerName = text(caller.label, compact ? 16 : 20,
                color(android.R.attr.textColorPrimary,
                Color.WHITE));
        callerName.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        callerName.setSingleLine(false);
        callerName.setHorizontallyScrolling(false);
        callerName.setMaxLines(Integer.MAX_VALUE);
        callerName.setEllipsize(null);
        callerName.setContentDescription("Requesting app: " + caller.label);
        callerCopy.addView(callerName);
        TextView request = text("is requesting root access", compact ? 14 : 15,
                color(android.R.attr.textColorSecondary, Color.GRAY));
        request.setPaddingRelative(0, dp(compact ? 2 : 4), 0, 0);
        callerCopy.addView(request);
        identity.addView(callerCopy);
        content.addView(identity);

        TextView packages = text(caller.packageNames, compact ? 12 : 13,
                color(android.R.attr.textColorSecondary, Color.GRAY));
        packages.setPaddingRelative(0, dp(compact ? 6 : 14), 0, 0);
        packages.setSingleLine(false);
        packages.setHorizontallyScrolling(false);
        packages.setMaxLines(Integer.MAX_VALUE);
        packages.setEllipsize(null);
        packages.setContentDescription("Requesting packages: " + caller.packageNames);
        content.addView(packages);

        TextView uid = text("Android UID " + pending.uid, compact ? 12 : 13,
                color(android.R.attr.textColorSecondary, Color.GRAY));
        uid.setPaddingRelative(0, dp(compact ? 2 : 4), 0, 0);
        content.addView(uid);

        TextView explanation = text(
                "Allow once applies only to this command. Always allow saves access for this UID until you revoke it.",
                compact ? 13 : 14, color(android.R.attr.textColorPrimary, Color.WHITE));
        explanation.setPaddingRelative(0, dp(compact ? 8 : 18), 0, 0);
        explanation.setLineSpacing(0f, compact ? 1.08f : 1.12f);
        content.addView(explanation);

        // Keep the decision footer outside the details ScrollView. The three
        // native controls are always reachable at the bottom of a short
        // large-text window, while the caller identity and explanation retain
        // their own scrolling viewport. The broker still owns the decision.
        LinearLayout actions = new LinearLayout(this);
        boolean stackButtons = shortLandscape || shouldStackButtons();
        actions.setOrientation(stackButtons
                ? LinearLayout.VERTICAL : LinearLayout.HORIZONTAL);
        actions.setGravity(shortLandscape
                ? Gravity.CENTER_HORIZONTAL | Gravity.CENTER_VERTICAL : Gravity.END);
        denyButton = decisionButton("Deny", 0, pending, "deny");
        allowOnceButton = decisionButton("Allow once", 1, pending, "allow-once");
        alwaysAllowButton = decisionButton("Always allow", 2, pending, "allow-always");
        if (shortLandscape) {
            int actionWidth = actionColumnWidth();
            LinearLayout.LayoutParams actionParams = new LinearLayout.LayoutParams(
                    actionWidth, ViewGroup.LayoutParams.MATCH_PARENT);
            actionParams.setMarginStart(dp(4));
            actionParams.setMarginEnd(edgeInset);
            shell.addView(actions, actionParams);
            addCompactLandscapeAction(actions, denyButton, true);
            addCompactLandscapeAction(actions, allowOnceButton, false);
            addCompactLandscapeAction(actions, alwaysAllowButton, false);
        } else {
            actions.setPaddingRelative(edgeInset, dp(compact ? 4 : 20),
                    edgeInset, dp(compact ? 4 : 8));
            shell.addView(actions, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        }
        if (!shortLandscape && actions.getOrientation() == LinearLayout.VERTICAL) {
            addStackedAction(actions, denyButton);
            addStackedAction(actions, allowOnceButton);
            addStackedAction(actions, alwaysAllowButton);
        } else if (!shortLandscape) {
            addInlineAction(actions, denyButton);
            addInlineAction(actions, allowOnceButton);
            addInlineAction(actions, alwaysAllowButton);
        }
        return shell;
    }

    private boolean isCompactConsentLayout() {
        float fontScale = getResources().getConfiguration().fontScale;
        return fontScale >= 1.7f || consentWidthDp() < 320f;
    }

    private boolean isShortLandscapeConsentLayout() {
        WindowManager manager = getSystemService(WindowManager.class);
        if (manager == null) return false;
        WindowMetrics metrics = manager.getCurrentWindowMetrics();
        int width = metrics.getBounds().width();
        int height = metrics.getBounds().height();
        Insets insets = metrics.getWindowInsets().getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
        width -= insets.left + insets.right;
        height -= insets.top + insets.bottom;
        float density = getResources().getDisplayMetrics().density;
        if (density <= 0f || width <= height) return false;
        float heightDp = height / density;
        return heightDp < 320f && isCompactConsentLayout();
    }

    private float consentWidthDp() {
        WindowManager manager = getSystemService(WindowManager.class);
        if (manager == null) return 0f;
        WindowMetrics metrics = manager.getCurrentWindowMetrics();
        int width = metrics.getBounds().width();
        Insets insets = metrics.getWindowInsets().getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
        width -= insets.left + insets.right;
        float density = getResources().getDisplayMetrics().density;
        return density <= 0f ? width : width / density;
    }

    private int consentEdgeInset() {
        float widthDp = consentWidthDp();
        if (widthDp > 0f && widthDp < 280f) {
            return dp(MeoMeoDesignTokens.NARROW_DIALOG_INSET_DP);
        }
        if (isCompactConsentLayout()) {
            return dp(MeoMeoDesignTokens.COMPACT_DIALOG_INSET_DP);
        }
        return dp(MeoMeoDesignTokens.REGULAR_DIALOG_INSET_DP);
    }

    /**
     * A horizontal icon/text row becomes unreadable when accessibility text
     * scaling or a narrow portrait window leaves less than a useful label
     * width.  Keep the icon and caller copy in one accessible header, but
     * stack them before measuring the text so the caller name and package can
     * wrap across the full content width.
     */
    private boolean shouldStackIdentity() {
        float fontScale = getResources().getConfiguration().fontScale;
        WindowManager manager = getSystemService(WindowManager.class);
        if (manager == null) return fontScale >= 1.7f;
        WindowMetrics metrics = manager.getCurrentWindowMetrics();
        int width = metrics.getBounds().width();
        Insets insets = metrics.getWindowInsets().getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
        width -= insets.left + insets.right;
        float density = getResources().getDisplayMetrics().density;
        float widthDp = density <= 0f ? width : width / density;
        return fontScale >= 1.7f || widthDp < 420f;
    }

    private Button decisionButton(String label, int role,
            RootConsentProtocol.Pending pending, String action) {
        Button button = new Button(this);
        button.setText(label);
        styleDecisionButton(button, role);
        button.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View view) {
                submitDecision(pending, action);
            }
        });
        return button;
    }

    private void addStackedAction(LinearLayout actions, Button button) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        params.topMargin = dp(isCompactConsentLayout() ? 2 : 4);
        actions.addView(button, params);
    }

    private void addInlineAction(LinearLayout actions, Button button) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        params.setMarginStart(dp(2));
        params.setMarginEnd(dp(2));
        actions.addView(button, params);
    }

    private void addCompactLandscapeAction(LinearLayout actions, Button button,
            boolean first) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        if (!first) params.topMargin = dp(4);
        actions.addView(button, params);
    }

    private int actionColumnWidth() {
        int width = dp(48);
        int widthSpec = View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED);
        int heightSpec = View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED);
        Button[] buttons = {denyButton, allowOnceButton, alwaysAllowButton};
        for (Button button : buttons) {
            if (button == null) continue;
            button.measure(widthSpec, heightSpec);
            width = Math.max(width, button.getMeasuredWidth());
        }
        return width;
    }

    private TextView text(String value, int size, int color) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(size);
        view.setTextColor(color);
        return view;
    }

    private int color(int attribute, int fallback) {
        android.util.TypedValue value = new android.util.TypedValue();
        if (!getTheme().resolveAttribute(attribute, value, true)) return fallback;
        if (value.resourceId != 0) {
            try {
                return getResources().getColorStateList(value.resourceId, getTheme())
                        .getDefaultColor();
            } catch (RuntimeException ignored) {
                // Fall through to the literal value when a platform theme
                // does not expose the resolved color resource.
            }
        }
        return value.type >= android.util.TypedValue.TYPE_FIRST_COLOR_INT
                && value.type <= android.util.TypedValue.TYPE_LAST_COLOR_INT
                ? value.data : fallback;
    }

    private void styleDecisionButton(Button button, int role) {
        if (button == null) return;
        button.setAllCaps(false);
        // Keep the user's font scale intact. The compact base size avoids
        // wrapping every action label into an unnecessarily tall footer at
        // 200% accessibility text while retaining a readable scaled result.
        button.setTextSize(isCompactConsentLayout() ? 12 : 14);
        button.setMinHeight(dp(MeoMeoDesignTokens.MIN_TARGET_DP));
        button.setMinWidth(dp(MeoMeoDesignTokens.MIN_TARGET_DP));
        int horizontalPadding = isCompactConsentLayout() ? 8 : 12;
        button.setPaddingRelative(dp(horizontalPadding), dp(isCompactConsentLayout() ? 4 : 6),
                dp(horizontalPadding), dp(isCompactConsentLayout() ? 4 : 6));
        button.setGravity(Gravity.CENTER);
        button.setSingleLine(false);
        button.setMaxLines(Integer.MAX_VALUE);
        button.setEllipsize(null);
        button.setHorizontallyScrolling(false);
        button.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        int primary = systemColor(isDark() ? "system_accent1_200" : "system_accent1_600",
                isDark() ? Color.rgb(213, 196, 255) : Color.rgb(82, 61, 140));
        int primaryPressed = systemColor(isDark() ? "system_accent1_300" : "system_accent1_700",
                isDark() ? Color.rgb(187, 169, 233) : Color.rgb(67, 48, 119));
        int primaryFocused = systemColor(isDark() ? "system_accent1_100" : "system_accent1_500",
                isDark() ? Color.rgb(232, 222, 255) : Color.rgb(105, 82, 164));
        int onPrimary = systemColor(isDark() ? "system_accent1_900" : "system_accent1_0",
                isDark() ? Color.rgb(45, 35, 69) : Color.WHITE);
        int primaryContainer = systemColor(isDark() ? "system_accent1_700" : "system_accent1_100",
                isDark() ? Color.rgb(70, 60, 106) : Color.rgb(234, 222, 255));
        int primaryContainerPressed = systemColor(isDark() ? "system_accent1_600" : "system_accent1_200",
                isDark() ? Color.rgb(88, 76, 126) : Color.rgb(219, 204, 246));
        int primaryContainerFocused = systemColor(isDark() ? "system_accent1_800" : "system_accent1_50",
                isDark() ? Color.rgb(96, 84, 138) : Color.rgb(244, 236, 255));
        int onPrimaryContainer = systemColor(isDark() ? "system_accent1_100" : "system_accent1_900",
                isDark() ? Color.rgb(232, 222, 255) : Color.rgb(42, 32, 67));
        int outline = systemColor(isDark() ? "system_neutral2_500" : "system_neutral2_300",
                isDark() ? Color.rgb(124, 120, 135) : Color.rgb(190, 184, 199));
        int surface = systemColor(isDark() ? "system_neutral1_800" : "system_neutral1_0",
                isDark() ? Color.rgb(30, 30, 36) : Color.WHITE);
        if (role == 0) {
            button.setTextColor(buttonTextColors(onPrimaryContainer, outline));
            button.setBackground(outlineButtonBackground(surface, primary, outline));
        } else if (role == 1) {
            button.setTextColor(buttonTextColors(onPrimaryContainer, outline));
            button.setBackground(tonalButtonBackground(primaryContainer,
                    primaryContainerPressed, primaryContainerFocused, primary));
        } else {
            button.setTextColor(buttonTextColors(onPrimary, primary));
            button.setBackground(tonalButtonBackground(primary, primaryPressed,
                    primaryFocused, primary));
        }
    }

    private ColorStateList buttonTextColors(int enabled, int disabled) {
        return new ColorStateList(new int[][] {
                new int[] {-android.R.attr.state_enabled}, new int[] {}
        }, new int[] {disabled, enabled});
    }

    private Drawable outlineButtonBackground(int surface, int pressed, int outline) {
        StateListDrawable states = new StateListDrawable();
        states.addState(new int[] {android.R.attr.state_pressed},
                rounded(pressed, controlRadius(), pressed));
        states.addState(new int[] {android.R.attr.state_focused},
                rounded(surface, controlRadius(), pressed));
        states.addState(new int[] {}, rounded(Color.TRANSPARENT, controlRadius(), outline));
        return new RippleDrawable(ColorStateList.valueOf(ripple(pressed)), states,
                rounded(Color.TRANSPARENT, controlRadius(), outline));
    }

    private Drawable tonalButtonBackground(int normal, int pressed, int focused, int stroke) {
        StateListDrawable states = new StateListDrawable();
        states.addState(new int[] {-android.R.attr.state_enabled},
                rounded(systemColor(isDark() ? "system_neutral1_700" : "system_neutral1_100",
                        isDark() ? Color.rgb(57, 56, 63) : Color.rgb(232, 229, 235)),
                        controlRadius(), Color.TRANSPARENT));
        states.addState(new int[] {android.R.attr.state_pressed},
                rounded(pressed, controlRadius(), stroke));
        states.addState(new int[] {android.R.attr.state_focused},
                rounded(focused, controlRadius(), stroke));
        states.addState(new int[] {}, rounded(normal, controlRadius(), Color.TRANSPARENT));
        return new RippleDrawable(ColorStateList.valueOf(ripple(stroke)), states,
                rounded(Color.TRANSPARENT, controlRadius(), stroke));
    }

    private int controlRadius() {
        return dp(MeoMeoDesignTokens.controlRadiusDp(isCompactConsentLayout()));
    }

    private MeoMeoContinuousCornerDrawable rounded(int fill, int radius, int stroke) {
        return MeoMeoContinuousCornerDrawable.create(fill, radius, stroke,
                stroke == Color.TRANSPARENT ? 0f : dp(1));
    }

    private int ripple(int source) {
        return Color.argb(42, Color.red(source), Color.green(source), Color.blue(source));
    }

    private int systemColor(String name, int fallback) {
        int id = getResources().getIdentifier(name, "color", "android");
        if (id == 0) return fallback;
        try {
            return getResources().getColorStateList(id, getTheme()).getDefaultColor();
        } catch (RuntimeException ignored) {
            return fallback;
        }
    }

    private boolean isDark() {
        return (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK)
                == Configuration.UI_MODE_NIGHT_YES;
    }

    private int dp(int value) {
        return MeoMeoDensity.dp(getResources(), value);
    }

    private void submitDecision(RootConsentProtocol.Pending pending, String action) {
        if (decisionSubmitted) return;
        decisionSubmitted = true;
        cancelStaleRequestCheck();
        displayedRequestId = 0L;
        setDecisionButtonsEnabled(false);
        if (dialog != null) {
            if (dialog.getButton(DialogInterface.BUTTON_NEGATIVE) != null) {
                dialog.getButton(DialogInterface.BUTTON_NEGATIVE).setEnabled(false);
            }
            if (dialog.getButton(DialogInterface.BUTTON_NEUTRAL) != null) {
                dialog.getButton(DialogInterface.BUTTON_NEUTRAL).setEnabled(false);
            }
            if (dialog.getButton(DialogInterface.BUTTON_POSITIVE) != null) {
                dialog.getButton(DialogInterface.BUTTON_POSITIVE).setEnabled(false);
            }
        }
        executor.execute(new Runnable() {
            @Override
            public void run() {
                boolean accepted = RootConsentProtocol.decide(ConsentActivity.this,
                        pending.requestId, action);
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        if (destroyed) return;
                        if (!accepted && !"deny".equals(action)) {
                            Toast.makeText(ConsentActivity.this,
                                    "The root request is no longer pending",
                                    Toast.LENGTH_SHORT).show();
                        }
                        if (dialog != null) dialog.dismiss();
                        finish();
                    }
                });
            }
        });
    }

    private void scheduleStaleRequestCheck(long requestId, long delayMs) {
        if (requestId == 0L || destroyed) return;
        mainHandler.removeCallbacks(staleRequestCheck);
        mainHandler.postDelayed(staleRequestCheck, Math.max(0L, delayMs));
    }

    private void cancelStaleRequestCheck() {
        mainHandler.removeCallbacks(staleRequestCheck);
    }

    /**
     * Reconciles the visible dialog with the daemon-owned pending slot. The
     * caller UID, request ID, and decision remain authenticated by the daemon;
     * this method only removes UI that no longer has a live request behind it.
     */
    private void reconcileDisplayedRequest(long expectedRequestId) {
        if (destroyed || expectedRequestId == 0L
                || displayedRequestId != expectedRequestId || reconciliationInFlight) return;
        reconciliationInFlight = true;
        executor.execute(new Runnable() {
            @Override
            public void run() {
                RootConsentProtocol.Pending current = RootConsentProtocol.poll(
                        ConsentActivity.this);
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        reconciliationInFlight = false;
                        if (destroyed || displayedRequestId != expectedRequestId) return;
                        if (current == null || current.requestId != expectedRequestId) {
                            dismissStaleDialog();
                        } else {
                            scheduleStaleRequestCheck(expectedRequestId, STALE_CHECK_RETRY_MS);
                        }
                    }
                });
            }
        });
    }

    private void dismissStaleDialog() {
        if (destroyed) return;
        decisionSubmitted = true;
        cancelStaleRequestCheck();
        displayedRequestId = 0L;
        setDecisionButtonsEnabled(false);
        if (dialog != null) {
            dialog.dismiss();
            dialog = null;
        }
        finish();
    }

    private void registerConsentSlotReceiver() {
        if (receiverRegistered) return;
        IntentFilter filter = new IntentFilter(
                RootConsentService.ACTION_CONSENT_SLOT_CLEARED);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(consentSlotReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(consentSlotReceiver, filter);
        }
        receiverRegistered = true;
    }

    private void unregisterConsentSlotReceiver() {
        if (!receiverRegistered) return;
        try {
            unregisterReceiver(consentSlotReceiver);
        } catch (IllegalArgumentException ignored) {
            // The activity may be torn down while Android is unregistering a
            // dynamic receiver. There is no external state to repair.
        }
        receiverRegistered = false;
    }

    /** A native ScrollView with an explicit viewport cap for short displays. */
    private static final class ConsentScrollView extends ScrollView {
        private int maxHeight = Integer.MAX_VALUE;

        ConsentScrollView(Context context) {
            super(context);
        }

        void setMaxHeight(int value) {
            int bounded = Math.max(1, value);
            if (maxHeight == bounded) return;
            maxHeight = bounded;
            requestLayout();
        }

        @Override
        protected void onMeasure(int widthMeasureSpec, int heightMeasureSpec) {
            if (maxHeight == Integer.MAX_VALUE) {
                super.onMeasure(widthMeasureSpec, heightMeasureSpec);
                return;
            }
            int mode = MeasureSpec.getMode(heightMeasureSpec);
            int size = MeasureSpec.getSize(heightMeasureSpec);
            int cap = maxHeight;
            if (mode == MeasureSpec.EXACTLY || mode == MeasureSpec.AT_MOST) {
                cap = Math.min(cap, size);
            }
            super.onMeasure(widthMeasureSpec,
                    MeasureSpec.makeMeasureSpec(Math.max(1, cap), MeasureSpec.AT_MOST));
        }
    }

    private static final class Caller {
        final String label;
        final String packageNames;
        final Drawable icon;

        Caller(String label, String packageNames, Drawable icon) {
            this.label = label;
            this.packageNames = packageNames;
            this.icon = icon;
        }
    }

    private void setDecisionButtonsEnabled(boolean enabled) {
        if (denyButton != null) denyButton.setEnabled(enabled);
        if (allowOnceButton != null) allowOnceButton.setEnabled(enabled);
        if (alwaysAllowButton != null) alwaysAllowButton.setEnabled(enabled);
    }
}
