// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.root;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.Build;
import android.util.Log;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Watches the single root-consent slot while the manager is installed.
 *
 * This is a narrow foreground service, not a second root broker. All reads
 * and writes still go through /system/bin/su, and the daemon authenticates
 * every wait and decision as the platform-signed manager. The service uses a
 * bounded daemon-side long poll instead of repeatedly forking `su`. Once a
 * request is announced, its ID is supplied to the next wait so the same
 * pending record does not cause a fork loop while the dialog is open. It is
 * started after boot and does not depend on the user opening the manager.
 */
public final class RootConsentService extends Service {
    /**
     * Internal same-package signal for the consent activity.  The activity
     * must close a dialog when the authenticated daemon slot disappears (for
     * example because the caller disconnects or the 45-second wait expires).
     * This is intentionally an explicit-package broadcast; no other app can
     * spoof the lifecycle signal or receive the pending UID.
     */
    static final String ACTION_CONSENT_SLOT_CLEARED =
            "dev.meomeoplayer.root.action.CONSENT_SLOT_CLEARED";
    static final String EXTRA_CLEARED_REQUEST_ID =
            "dev.meomeoplayer.root.extra.CLEARED_REQUEST_ID";
    private static final long WAIT_RETRY_DELAY_MS = 2_000L;
    private static final long WAIT_REOPEN_DELAY_MS = 100L;
    private static final String SERVICE_CHANNEL_ID = "meomeo_root_service";
    private static final String REQUEST_CHANNEL_ID = "meomeo_root_consent";
    private static final int SERVICE_NOTIFICATION_ID = 0x4D51;
    private static final int REQUEST_NOTIFICATION_ID = 0x4D52;
    private static final String TAG = "MeoMeoRootConsent";

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private boolean stopped;
    private long announcedRequestId;

    public static void ensureStarted(Context context) {
        try {
            Context applicationContext = context.getApplicationContext();
            Intent intent = new Intent(applicationContext, RootConsentService.class);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                applicationContext.startForegroundService(intent);
            } else {
                applicationContext.startService(intent);
            }
        } catch (RuntimeException ignored) {
            // The product grants START_FOREGROUND_SERVICES_FROM_BACKGROUND to
            // this platform-signed package. Keep this guard for a malformed
            // image so boot does not crash the system server; the requester's
            // su call still times out and fails closed if the service cannot
            // be started.
            Log.e(TAG, "could not start root consent service", ignored);
        }
    }

    @Override
    public void onCreate() {
        super.onCreate();
        createNotificationChannel();
        if (!promoteToForeground()) {
            stopped = true;
            stopSelf();
            return;
        }
        scheduleWait(0L);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        return stopped ? START_NOT_STICKY : START_STICKY;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public void onDestroy() {
        stopped = true;
        mainHandler.removeCallbacksAndMessages(null);
        executor.shutdownNow();
        super.onDestroy();
    }

    private void scheduleWait(long delayMs) {
        mainHandler.postDelayed(new Runnable() {
            @Override
            public void run() {
                waitForPendingRequest();
            }
        }, delayMs);
    }

    private void waitForPendingRequest() {
        if (stopped) return;
        final long knownRequestId = announcedRequestId;
        executor.execute(new Runnable() {
            @Override
            public void run() {
                RootConsentProtocol.WaitResult result =
                        RootConsentProtocol.waitForPending(RootConsentService.this,
                                knownRequestId);
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        if (stopped) return;
                        if (!result.successful) {
                            // A broken daemon should not create a tight
                            // process loop. Retry slowly while preserving the
                            // last announced request ID.
                            scheduleWait(WAIT_RETRY_DELAY_MS);
                            return;
                        }
                        RootConsentProtocol.Pending pending = result.pending;
                        if (pending == null) {
                            if (announcedRequestId != 0L) {
                                long clearedRequestId = announcedRequestId;
                                announcedRequestId = 0L;
                                notifyConsentSlotCleared(clearedRequestId);
                            }
                        } else if (pending.requestId != announcedRequestId) {
                            announcedRequestId = pending.requestId;
                            showConsentActivity(pending);
                        }
                        scheduleWait(WAIT_REOPEN_DELAY_MS);
                    }
                });
            }
        });
    }

    private void notifyConsentSlotCleared(long requestId) {
        Intent intent = new Intent(ACTION_CONSENT_SLOT_CLEARED)
                .setPackage(getPackageName())
                .putExtra(EXTRA_CLEARED_REQUEST_ID, requestId);
        sendBroadcast(intent);
    }

    private void showConsentActivity(RootConsentProtocol.Pending pending) {
        // startActivity() can be silently rejected by BAL policy when a
        // product loses its privilege allowlist. Keep a real notification
        // fallback visible even in that case; ConsentActivity cancels it as
        // soon as the native dialog is actually created.
        showFallbackNotification(pending);
        Intent intent = new Intent(this, ConsentActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                        | Intent.FLAG_ACTIVITY_SINGLE_TOP
                        | Intent.FLAG_ACTIVITY_CLEAR_TOP)
                // The activity treats these only as a launch hint and always
                // re-queries the daemon before showing any app identity.
                .putExtra(ConsentActivity.EXTRA_REQUEST_ID, pending.requestId);
        try {
            startActivity(intent);
        } catch (RuntimeException error) {
            Log.e(TAG, "could not open root consent activity", error);
        }
    }

    private void createNotificationChannel() {
        NotificationManager manager = getSystemService(NotificationManager.class);
        if (manager == null) return;
        NotificationChannel serviceChannel = new NotificationChannel(SERVICE_CHANNEL_ID,
                "MeoMeo Root service", NotificationManager.IMPORTANCE_LOW);
        serviceChannel.setDescription("Keeps root access requests available after boot");
        manager.createNotificationChannel(serviceChannel);
        NotificationChannel requestChannel = new NotificationChannel(REQUEST_CHANNEL_ID,
                "Root access requests", NotificationManager.IMPORTANCE_HIGH);
        requestChannel.setDescription("Shows when an app is waiting for root approval");
        manager.createNotificationChannel(requestChannel);
    }

    private boolean promoteToForeground() {
        int icon = notificationIcon();
        Notification notification = new Notification.Builder(this, SERVICE_CHANNEL_ID)
                .setSmallIcon(icon)
                .setContentTitle("MeoMeo Root is active")
                .setContentText("Waiting for root access requests")
                .setCategory(Notification.CATEGORY_SERVICE)
                .setOngoing(true)
                .setShowWhen(false)
                .build();
        try {
            startForeground(SERVICE_NOTIFICATION_ID, notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        } catch (RuntimeException error) {
            Log.e(TAG, "root consent service lacks its foreground privilege contract", error);
            return false;
        }
        return true;
    }

    private void showFallbackNotification(RootConsentProtocol.Pending pending) {
        NotificationManager manager = getSystemService(NotificationManager.class);
        if (manager == null) return;
        Intent intent = new Intent(this, ConsentActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        PendingIntent pendingIntent = PendingIntent.getActivity(this, 0, intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        String callerLabel = resolveCallerLabel(pending == null ? -1 : pending.uid);
        Notification notification = new Notification.Builder(this, REQUEST_CHANNEL_ID)
                .setSmallIcon(notificationIcon())
                .setContentTitle("Root access request")
                .setContentText(callerLabel + " is waiting for root approval")
                .setContentIntent(pendingIntent)
                .setAutoCancel(true)
                .setCategory(Notification.CATEGORY_SYSTEM)
                .build();
        manager.notify(REQUEST_NOTIFICATION_ID, notification);
    }

    private int notificationIcon() {
        int icon = getResources().getIdentifier(
                "phosphor_shield_check_bold", "drawable", getPackageName());
        if (icon != 0) return icon;
        // Keep a package-owned fallback for a damaged resource table; the
        // normal packaged path above is always the Phosphor notification glyph.
        int foreground = getResources().getIdentifier(
                "ic_root_foreground", "drawable", getPackageName());
        return foreground != 0 ? foreground : android.R.drawable.sym_def_app_icon;
    }

    /**
     * Resolve the authenticated UID to the installed app labels at the point
     * the request notification is created. If package metadata is unavailable,
     * retain the UID so the notification never presents an invented identity.
     */
    private String resolveCallerLabel(int uid) {
        if (uid < 0) return "An app";
        PackageManager packageManager = getPackageManager();
        String[] packages;
        try {
            packages = packageManager.getPackagesForUid(uid);
        } catch (RuntimeException error) {
            return "UID " + uid;
        }
        List<String> labels = new ArrayList<>();
        if (packages != null) {
            for (String packageName : packages) {
                if (packageName == null || packageName.isEmpty()) continue;
                try {
                    ApplicationInfo info = packageManager.getApplicationInfo(packageName, 0);
                    CharSequence label = packageManager.getApplicationLabel(info);
                    labels.add(label == null || label.length() == 0
                            ? packageName : label.toString());
                } catch (PackageManager.NameNotFoundException ignored) {
                    labels.add(packageName);
                } catch (RuntimeException error) {
                    labels.add(packageName);
                }
            }
        }
        if (labels.isEmpty()) return "UID " + uid;
        Collections.sort(labels, String.CASE_INSENSITIVE_ORDER);
        StringBuilder value = new StringBuilder();
        for (String label : labels) {
            if (value.length() > 0) value.append(", ");
            value.append(label);
        }
        return value.toString();
    }

    static void cancelRequestNotification(Context context) {
        NotificationManager manager = context.getSystemService(NotificationManager.class);
        if (manager != null) manager.cancel(REQUEST_NOTIFICATION_ID);
    }
}
