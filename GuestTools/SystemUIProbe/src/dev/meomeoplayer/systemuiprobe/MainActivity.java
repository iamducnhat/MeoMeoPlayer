// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.systemuiprobe;

import android.Manifest;
import android.app.Activity;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.WallpaperManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.BitmapFactory;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.Typeface;
import android.media.MediaMetadata;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.Locale;

/**
 * Exercises real Android permission, notification, media-session, and
 * wallpaper services. It does not draw or replace any SystemUI surface.
 */
public final class MainActivity extends Activity {
    private static final int CAMERA_REQUEST = 2001;
    private static final int NOTIFICATION_REQUEST = 2002;
    private static final int NOTIFICATION_ID = 4101;
    private static final String CHANNEL_ID = "systemui_probe";
    /** QA-only mode used by the physical navigation harness. */
    private static final String MODE_EXTRA = "meomeo_mode";
    private static final String EDGE_NAVIGATION_MODE = "physical_navigation";
    private static final String EDGE_SURFACE_DESCRIPTION =
            "Physical navigation edge test surface";
    private static final String EDGE_MARKER_DESCRIPTION =
            "Physical navigation edge marker";
    private static final int MAX_IMAGE_BYTES = 64 * 1024 * 1024;
    private static final int MAX_IMAGE_DIMENSION = 16_384;
    private static final long MAX_IMAGE_PIXELS = 64L * 1024L * 1024L;

    private TextView status;
    private TextView cameraStatus;
    private TextView notificationStatus;
    private TextView mediaStatus;
    private TextView wallpaperStatus;
    private boolean pendingMedia;
    private MediaSession mediaSession;
    private boolean edgeNavigationMode;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        setTheme(isDarkMode() ? android.R.style.Theme_Material_NoActionBar
                : android.R.style.Theme_Material_Light_NoActionBar);
        super.onCreate(savedInstanceState);
        edgeNavigationMode = isEdgeNavigationIntent(getIntent());
        configureSystemBars();
        setContentView(edgeNavigationMode ? buildEdgeNavigationContent() : buildContent());
        handleIntent(getIntent());
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        boolean requestedEdgeMode = isEdgeNavigationIntent(intent);
        if (requestedEdgeMode != edgeNavigationMode) {
            edgeNavigationMode = requestedEdgeMode;
            setContentView(edgeNavigationMode ? buildEdgeNavigationContent() : buildContent());
        }
        handleIntent(intent);
    }

    @Override
    protected void onDestroy() {
        if (mediaSession != null) {
            mediaSession.setActive(false);
            mediaSession.release();
            mediaSession = null;
        }
        super.onDestroy();
    }

    private View buildContent() {
        final ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        // Keep the native scroll viewport clipped to its system-window
        // padding.  Leaving this false lets a large-font scroll settle with
        // an action button underneath the status bar, where UiAutomator can
        // report a clickable node that is not actually tappable.
        scroll.setClipToPadding(true);
        scroll.setBackgroundColor(backgroundColor());

        final LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(20), dp(16), dp(20), dp(24));
        scroll.addView(root);
        scroll.setOnApplyWindowInsetsListener((view, insets) -> {
            int systemTypes = WindowInsets.Type.statusBars()
                    | WindowInsets.Type.navigationBars()
                    | WindowInsets.Type.displayCutout();
            Insets system = insets.getInsets(systemTypes);
            Insets ime = insets.getInsets(WindowInsets.Type.ime());
            // Padding belongs to the ScrollView viewport, not the scrolling
            // child.  With clipToPadding=true the child can scroll normally
            // while its controls remain outside status-bar, cutout, nav-bar,
            // and IME occlusion regions.
            int left = Math.max(system.left, 0);
            int top = Math.max(system.top, 0);
            int right = Math.max(system.right, 0);
            int bottom = Math.max(system.bottom, ime.bottom);
            scroll.setPadding(left, top, right, bottom);
            return insets;
        });

        TextView title = text("MeoMeo SystemUI Probe", 24, primaryText());
        title.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        root.addView(title, params(0));
        root.addView(text("Exercise the guest's real Android system surfaces.", 14,
                secondaryText()), params(4));

        status = text("Ready", 13, secondaryText());
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        root.addView(status, params(14));

        root.addView(sectionLabel("Permissions"), params(18));
        cameraStatus = text(cameraState(), 13, secondaryText());
        root.addView(cameraStatus, params(4));
        Button camera = actionButton("Request camera access");
        camera.setContentDescription("Request camera permission");
        camera.setOnClickListener(view -> requestCamera());
        root.addView(camera, buttonParams(8));

        root.addView(sectionLabel("Notifications"), params(20));
        notificationStatus = text(notificationState(), 13, secondaryText());
        root.addView(notificationStatus, params(4));
        Button notification = actionButton("Post a notification");
        notification.setContentDescription("Post a real Android notification");
        notification.setOnClickListener(view -> requestOrPostNotification());
        root.addView(notification, buttonParams(8));

        root.addView(sectionLabel("Media"), params(20));
        mediaStatus = text("No media session is active.", 13, secondaryText());
        root.addView(mediaStatus, params(4));
        Button media = actionButton("Start media notification");
        media.setContentDescription("Start a real Android media notification");
        media.setOnClickListener(view -> requestOrStartMedia());
        root.addView(media, buttonParams(8));

        root.addView(sectionLabel("Wallpaper"), params(20));
        wallpaperStatus = text(wallpaperDescription(), 13, secondaryText());
        wallpaperStatus.setMaxLines(5);
        root.addView(wallpaperStatus, params(4));
        Button wallpaper = actionButton("Apply external-files wallpaper");
        wallpaper.setContentDescription("Apply the provided image as the system wallpaper");
        wallpaper.setOnClickListener(view -> applyWallpaperFromIntentOrDefault());
        root.addView(wallpaper, buttonParams(8));
        TextView command = text("Automation: am start -n " + getPackageName()
                + "/.MainActivity --es action wallpaper --es filename wallpaper.jpg",
                12, tertiaryText());
        command.setTextIsSelectable(true);
        root.addView(command, params(8));

        scroll.requestApplyInsets();
        return scroll;
    }

    /**
     * Build the deliberately non-scrollable surface used by the physical
     * navigation QA check. The ordinary probe keeps its ScrollView and all
     * of its controls; this mode is selected only by the runner's explicit
     * intent extra so an edge swipe cannot be consumed by probe content.
     */
    private View buildEdgeNavigationContent() {
        final FrameLayout surface = new FrameLayout(this);
        surface.setContentDescription(EDGE_SURFACE_DESCRIPTION);
        surface.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        surface.setFocusable(false);
        surface.setClickable(false);
        surface.setBackgroundColor(backgroundColor());

        // Keep one stable, non-interactive semantic marker in the middle of
        // the display. The runner derives all edge lanes from this marker
        // and verifies that no package-owned scrollable node exists before it
        // dispatches the swipe.
        View marker = new View(this);
        marker.setContentDescription(EDGE_MARKER_DESCRIPTION);
        marker.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        marker.setFocusable(false);
        marker.setClickable(false);
        FrameLayout.LayoutParams markerParams = new FrameLayout.LayoutParams(
                dp(160), dp(80), Gravity.CENTER);
        surface.addView(marker, markerParams);
        return surface;
    }

    private boolean isEdgeNavigationIntent(Intent intent) {
        return intent != null && EDGE_NAVIGATION_MODE.equals(
                intent.getStringExtra(MODE_EXTRA));
    }

    private void handleIntent(Intent intent) {
        if (intent != null && "wallpaper".equalsIgnoreCase(
                intent.getStringExtra("action"))) {
            runOnUiThread(this::applyWallpaperFromIntentOrDefault);
        }
    }

    private void requestCamera() {
        if (Build.VERSION.SDK_INT >= 23 && checkSelfPermission(Manifest.permission.CAMERA)
                != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.CAMERA}, CAMERA_REQUEST);
            return;
        }
        updateCamera("Camera permission is already granted.");
    }

    private void requestOrPostNotification() {
        if (needsNotificationPermission()) {
            pendingMedia = false;
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS},
                    NOTIFICATION_REQUEST);
            updateNotification("Waiting for notification permission…");
            return;
        }
        postNotification();
    }

    private void requestOrStartMedia() {
        if (needsNotificationPermission()) {
            pendingMedia = true;
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS},
                    NOTIFICATION_REQUEST);
            updateMedia("Waiting for notification permission…");
            return;
        }
        startMediaNotification();
    }

    private boolean needsNotificationPermission() {
        return Build.VERSION.SDK_INT >= 33
                && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED;
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions,
            int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        boolean granted = grantResults.length > 0
                && grantResults[0] == PackageManager.PERMISSION_GRANTED;
        if (requestCode == CAMERA_REQUEST) {
            updateCamera(granted ? "Camera permission granted by the system."
                    : "Camera permission denied. Change it later in App info.");
        } else if (requestCode == NOTIFICATION_REQUEST) {
            if (granted) {
                if (pendingMedia) {
                    pendingMedia = false;
                    startMediaNotification();
                } else {
                    postNotification();
                }
            } else {
                pendingMedia = false;
                updateNotification("Notifications are disabled for this probe app.");
                updateMedia("Media notification needs notification permission.");
            }
        }
    }

    private void postNotification() {
        NotificationManager manager = getSystemService(NotificationManager.class);
        if (manager == null) {
            updateNotification("Notification service is unavailable.");
            return;
        }
        createChannel(manager);
        PendingIntent content = launchPendingIntent(1);
        Notification notification = new Notification.Builder(this, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle("MeoMeo SystemUI Probe")
                .setContentText("A real notification posted for SystemUI validation.")
                .setContentIntent(content)
                .setAutoCancel(true)
                .setCategory(Notification.CATEGORY_STATUS)
                .build();
        manager.notify(NOTIFICATION_ID, notification);
        updateNotification("Notification posted to the guest shade.");
        setStatus("Notification posted.");
    }

    private void startMediaNotification() {
        NotificationManager manager = getSystemService(NotificationManager.class);
        if (manager == null) {
            updateMedia("Notification service is unavailable.");
            return;
        }
        createChannel(manager);
        if (mediaSession != null) {
            mediaSession.setActive(false);
            mediaSession.release();
        }
        mediaSession = new MediaSession(this, "MeoMeoSystemUIProbe");
        mediaSession.setMetadata(new MediaMetadata.Builder()
                .putString(MediaMetadata.METADATA_KEY_TITLE, "SystemUI media test")
                .putString(MediaMetadata.METADATA_KEY_ARTIST, "MeoMeoPlayer")
                .build());
        mediaSession.setPlaybackState(new PlaybackState.Builder()
                .setActions(PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE
                        | PlaybackState.ACTION_SKIP_TO_NEXT)
                .setState(PlaybackState.STATE_PLAYING, 0, 1.0f)
                .build());
        mediaSession.setActive(true);
        PendingIntent content = launchPendingIntent(2);
        Notification.Action pause = new Notification.Action.Builder(
                android.graphics.drawable.Icon.createWithResource(this,
                        android.R.drawable.ic_media_pause), "Pause", content).build();
        Notification notification = new Notification.Builder(this, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_media_play)
                .setContentTitle("SystemUI media test")
                .setContentText("Media session is active")
                .setContentIntent(content)
                .addAction(pause)
                .setStyle(new Notification.MediaStyle().setMediaSession(
                        mediaSession.getSessionToken()).setShowActionsInCompactView(0))
                .setOngoing(true)
                .setCategory(Notification.CATEGORY_TRANSPORT)
                .build();
        manager.notify(NOTIFICATION_ID + 1, notification);
        updateMedia("Media session and media notification are active.");
        setStatus("Media notification posted.");
    }

    private PendingIntent launchPendingIntent(int requestCode) {
        Intent launch = new Intent(this, MainActivity.class);
        return PendingIntent.getActivity(this, requestCode, launch,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    private void createChannel(NotificationManager manager) {
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationChannel channel = new NotificationChannel(CHANNEL_ID,
                    "SystemUI probe", NotificationManager.IMPORTANCE_DEFAULT);
            channel.setDescription("Temporary notifications used for emulator validation.");
            manager.createNotificationChannel(channel);
        }
    }

    private void applyWallpaperFromIntentOrDefault() {
        Intent intent = getIntent();
        String requested = intent == null ? null : intent.getStringExtra("filename");
        if (TextUtils.isEmpty(requested) && intent != null) {
            requested = intent.getStringExtra("image_path");
        }
        if (TextUtils.isEmpty(requested)) requested = "wallpaper.jpg";
        try {
            File image = resolveExternalImage(requested);
            validateImage(image);
            try (InputStream stream = new FileInputStream(image)) {
                WallpaperManager.getInstance(this).setStream(stream, null, true,
                        WallpaperManager.FLAG_SYSTEM);
            }
            updateWallpaper("Applied " + image.getName() + " as the system wallpaper.");
            setStatus("Wallpaper applied.");
        } catch (IOException | SecurityException | IllegalArgumentException error) {
            updateWallpaper("Wallpaper not applied: " + safeMessage(error));
            setStatus("Wallpaper action failed.");
        }
    }

    private File resolveExternalImage(String requested) throws IOException {
        File external = getExternalFilesDir(null);
        if (external == null) throw new IOException("external files storage is unavailable");
        File baseCanonical = external.getCanonicalFile();
        File candidate = new File(requested);
        if (!candidate.isAbsolute()) {
            boolean includesPictures = requested.equals(Environment.DIRECTORY_PICTURES)
                    || requested.startsWith(Environment.DIRECTORY_PICTURES + File.separator);
            candidate = includesPictures ? new File(baseCanonical, requested)
                    : new File(new File(baseCanonical, Environment.DIRECTORY_PICTURES), requested);
        }
        File canonical = candidate.getCanonicalFile();
        String basePath = baseCanonical.getPath() + File.separator;
        if (!canonical.getPath().startsWith(basePath)) {
            throw new IOException("image must be inside this app's external-files directory");
        }
        return canonical;
    }

    private void validateImage(File image) throws IOException {
        if (!image.isFile()) throw new IOException("file not found: " + image.getName());
        if (image.length() <= 0 || image.length() > MAX_IMAGE_BYTES) {
            throw new IOException("image size must be between 1 byte and 64 MiB");
        }
        BitmapFactory.Options bounds = new BitmapFactory.Options();
        bounds.inJustDecodeBounds = true;
        try (InputStream stream = new FileInputStream(image)) {
            BitmapFactory.decodeStream(stream, null, bounds);
        }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
            throw new IOException("file is not a readable bitmap image");
        }
        if (bounds.outWidth > MAX_IMAGE_DIMENSION || bounds.outHeight > MAX_IMAGE_DIMENSION
                || ((long) bounds.outWidth * bounds.outHeight) > MAX_IMAGE_PIXELS) {
            throw new IOException("image dimensions are too large for this probe");
        }
    }

    private String cameraState() {
        return checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
                ? "Camera permission is granted." : "Camera permission has not been granted.";
    }

    private String notificationState() {
        return needsNotificationPermission() ? "Notification permission is waiting for your choice."
                : "Notification permission is available.";
    }

    private String wallpaperDescription() {
        File base = getExternalFilesDir(Environment.DIRECTORY_PICTURES);
        return "Streams wallpaper.jpg from " + (base == null ? "app external files" : base.getPath())
                + ". The image is never bundled in this APK.";
    }

    private void updateCamera(String value) {
        if (cameraStatus != null) cameraStatus.setText(value);
        setStatus(value);
    }

    private void updateNotification(String value) {
        if (notificationStatus != null) notificationStatus.setText(value);
    }

    private void updateMedia(String value) {
        if (mediaStatus != null) mediaStatus.setText(value);
    }

    private void updateWallpaper(String value) {
        if (wallpaperStatus != null) wallpaperStatus.setText(value);
    }

    private void setStatus(String value) {
        if (status != null) status.setText(value);
    }

    private Button actionButton(String label) {
        Button button = new Button(this);
        button.setText(label);
        button.setTextSize(14);
        button.setAllCaps(false);
        button.setMinHeight(dp(48));
        button.setMinWidth(dp(48));
        button.setGravity(Gravity.CENTER);
        button.setFocusable(true);
        return button;
    }

    private TextView sectionLabel(String value) {
        TextView label = text(value, 13, primaryText());
        label.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        return label;
    }

    private TextView text(String value, int size, int color) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(size);
        view.setTextColor(color);
        return view;
    }

    private LinearLayout.LayoutParams params(int topMargin) {
        LinearLayout.LayoutParams value = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        value.topMargin = dp(topMargin);
        return value;
    }

    private LinearLayout.LayoutParams buttonParams(int topMargin) {
        LinearLayout.LayoutParams value = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, dp(48));
        value.topMargin = dp(topMargin);
        return value;
    }

    private void configureSystemBars() {
        getWindow().setDecorFitsSystemWindows(true);
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        int background = backgroundColor();
        getWindow().setStatusBarColor(background);
        getWindow().setNavigationBarColor(background);
        int flags = getWindow().getDecorView().getSystemUiVisibility();
        flags &= ~(View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                | View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
        if (isDarkMode()) {
            flags &= ~View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR;
            flags &= ~View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
        } else {
            flags |= View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR;
            flags |= View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
        }
        getWindow().getDecorView().setSystemUiVisibility(flags);
    }

    private int backgroundColor() {
        return systemColor(isDarkMode() ? "system_neutral1_900" : "system_neutral1_10",
                isDarkMode() ? Color.rgb(26, 27, 32) : Color.rgb(248, 247, 252));
    }

    private int primaryText() {
        return systemColor(isDarkMode() ? "system_neutral1_100" : "system_neutral1_1000",
                isDarkMode() ? Color.rgb(241, 240, 247) : Color.rgb(31, 29, 36));
    }

    private int secondaryText() {
        return systemColor(isDarkMode() ? "system_neutral2_200" : "system_neutral2_700",
                isDarkMode() ? Color.rgb(202, 198, 211) : Color.rgb(88, 84, 96));
    }

    private int tertiaryText() {
        return systemColor(isDarkMode() ? "system_neutral2_300" : "system_neutral2_600",
                isDarkMode() ? Color.rgb(168, 164, 178) : Color.rgb(111, 106, 120));
    }

    private boolean isDarkMode() {
        return (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK)
                == Configuration.UI_MODE_NIGHT_YES;
    }

    private int systemColor(String name, int fallback) {
        int id = getResources().getIdentifier(name, "color", "android");
        if (id == 0) return fallback;
        try {
            return getResources().getColor(id, getTheme());
        } catch (RuntimeException error) {
            return fallback;
        }
    }

    private String safeMessage(Exception error) {
        String message = error.getMessage();
        return message == null || message.trim().isEmpty()
                ? error.getClass().getSimpleName().toLowerCase(Locale.ROOT) : message;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }
}
