// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.root;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.os.Process;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/**
 * Removes a persisted UID grant after the last package using that UID leaves
 * the guest. This prevents an unrelated future install from inheriting a
 * previous package's root grant through Android UID reuse.
 */
public final class PackageRemovedReceiver extends BroadcastReceiver {
    private static final String TAG = "MeoMeoRoot";
    private static final String SU = "/system/bin/su";
    private static final int MAX_OUTPUT = 64 * 1024;
    private static final long TIMEOUT_MS = 8_000L;

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null) return;
        if (Intent.ACTION_PACKAGE_REMOVED.equals(intent.getAction())
                && intent.getBooleanExtra(Intent.EXTRA_REPLACING, false)) {
            return;
        }
        int uid = intent.getIntExtra(Intent.EXTRA_UID, -1);
        if (uid < Process.FIRST_APPLICATION_UID) return;

        PendingResult pending = goAsync();
        Context appContext = context.getApplicationContext();
        Thread worker = new Thread(() -> {
            try {
                // A shared UID remains valid while any package still owns it.
                if (isUidStillInstalled(appContext, uid)) return;
                revoke(uid);
            } finally {
                pending.finish();
            }
        }, "meomeo-root-revoke-" + uid);
        worker.start();
    }

    private static boolean isUidStillInstalled(Context context, int uid) {
        try {
            PackageManager manager = context.getPackageManager();
            for (ApplicationInfo info : manager.getInstalledApplications(
                    PackageManager.GET_META_DATA)) {
                if (info != null && info.uid == uid) return true;
            }
        } catch (RuntimeException error) {
            // Do not revoke based on an incomplete package view. The daemon's
            // persisted grant can be reviewed explicitly in MeoMeoRoot.
            Log.w(TAG, "Unable to verify UID " + uid + " after package removal", error);
            return true;
        }
        return false;
    }

    private static void revoke(int uid) {
        ProcessHandle handle = new ProcessHandle();
        try {
            handle.process = new ProcessBuilder(SU, "--rootctl", "revoke", Integer.toString(uid))
                    .redirectErrorStream(true).start();
            InputStream stream = handle.process.getInputStream();
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            byte[] buffer = new byte[4096];
            long deadline = System.nanoTime() + TIMEOUT_MS * 1_000_000L;
            while (handle.process.isAlive() && System.nanoTime() < deadline) {
                drain(stream, output, buffer);
                Thread.sleep(20L);
            }
            if (handle.process.isAlive()) {
                handle.process.destroyForcibly();
                Log.w(TAG, "Timed out revoking UID " + uid);
                return;
            }
            drainUntilEnd(stream, output, buffer);
            if (handle.process.exitValue() != 0) {
                Log.w(TAG, "Failed to revoke UID " + uid + ": "
                        + new String(output.toByteArray(), StandardCharsets.UTF_8).trim());
            }
        } catch (IOException error) {
            Log.w(TAG, "Unable to revoke UID " + uid, error);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            if (handle.process != null) handle.process.destroyForcibly();
        } finally {
            if (handle.process != null) handle.process.destroy();
        }
    }

    private static void drain(InputStream stream, ByteArrayOutputStream output, byte[] buffer)
            throws IOException {
        while (stream.available() > 0) {
            int count = stream.read(buffer);
            if (count < 0) return;
            int remaining = MAX_OUTPUT - output.size();
            if (remaining > 0) output.write(buffer, 0, Math.min(count, remaining));
        }
    }

    private static void drainUntilEnd(InputStream stream, ByteArrayOutputStream output, byte[] buffer)
            throws IOException {
        int count;
        while ((count = stream.read(buffer)) >= 0) {
            int remaining = MAX_OUTPUT - output.size();
            if (remaining > 0) output.write(buffer, 0, Math.min(count, remaining));
        }
    }

    private static final class ProcessHandle {
        java.lang.Process process;
    }
}
