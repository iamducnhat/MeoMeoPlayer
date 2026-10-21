// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import android.app.Activity;
import android.graphics.Color;
import android.os.Bundle;
import android.os.Process;
import android.util.Log;
import android.view.Gravity;
import android.widget.LinearLayout;
import android.widget.TextView;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

/**
 * A deliberately ordinary Android app used by the managed-root acceptance
 * flow. The host can launch this Activity, but the command below is created
 * inside this app process. That makes the broker see this app's UID and SELinux
 * peer rather than the UID of an adb shell.
 *
 * The app has no runtime permissions and does not inspect another process. It
 * emits one JSON log line per launch so the host can verify the caller UID,
 * the app-side su result, and the nonce belonging to one fenced guest boot.
 */
public final class MainActivity extends Activity {
    private static final String TAG = "RootProbe";
    private static final String RESULT_MARKER = "ROOT_PROBE_RESULT ";
    private static final int MAX_OUTPUT_BYTES = 16 * 1024;
    private static final long DEFAULT_COMMAND_TIMEOUT_MS = 5_000L;
    private static final long MAX_COMMAND_TIMEOUT_MS = 60_000L;
    private static final long MIN_COMMAND_TIMEOUT_MS = 1_000L;
    /** Test-only launch override for the 45-second native consent window. */
    private static final String COMMAND_TIMEOUT_EXTRA =
            "root_probe_command_timeout_ms";

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private volatile boolean destroyed;
    private TextView resultView;
    private String nonce = "manual";
    private long commandTimeoutMs = DEFAULT_COMMAND_TIMEOUT_MS;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(buildContent());
        readNonce(getIntent());
        readCommandTimeout(getIntent());
        runProbe();
    }

    @Override
    protected void onNewIntent(android.content.Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        readNonce(intent);
        readCommandTimeout(intent);
        runProbe();
    }

    @Override
    protected void onDestroy() {
        destroyed = true;
        executor.shutdownNow();
        super.onDestroy();
    }

    private LinearLayout buildContent() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setGravity(Gravity.CENTER_HORIZONTAL);
        root.setPadding(32, 32, 32, 32);
        root.setBackgroundColor(Color.rgb(247, 248, 250));

        TextView title = new TextView(this);
        title.setText("MeoMeo Root Probe");
        title.setTextSize(24.0f);
        title.setTextColor(Color.rgb(24, 28, 36));
        title.setGravity(Gravity.CENTER);
        root.addView(title, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT));

        resultView = new TextView(this);
        resultView.setTextSize(15.0f);
        resultView.setTextColor(Color.rgb(56, 62, 72));
        resultView.setPadding(0, 28, 0, 0);
        root.addView(resultView, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT));
        return root;
    }

    private void readNonce(android.content.Intent intent) {
        String requested = intent == null ? null : intent.getStringExtra("root_probe_nonce");
        if (requested != null && !requested.trim().isEmpty()) {
            nonce = requested.trim();
        }
    }

    private void readCommandTimeout(android.content.Intent intent) {
        commandTimeoutMs = DEFAULT_COMMAND_TIMEOUT_MS;
        if (intent == null) return;
        Object raw = intent.getExtras() == null
                ? null : intent.getExtras().get(COMMAND_TIMEOUT_EXTRA);
        String requested = raw instanceof String
                ? (String) raw
                : raw instanceof Number ? String.valueOf(raw) : null;
        if (requested == null || requested.trim().isEmpty()) return;
        try {
            long parsed = Long.parseLong(requested.trim());
            if (parsed < MIN_COMMAND_TIMEOUT_MS || parsed > MAX_COMMAND_TIMEOUT_MS) {
                Log.w(TAG, "Ignoring out-of-range command timeout: " + parsed
                        + "ms; using default " + DEFAULT_COMMAND_TIMEOUT_MS + "ms");
                return;
            }
            commandTimeoutMs = parsed;
        } catch (NumberFormatException error) {
            Log.w(TAG, "Ignoring invalid command timeout extra", error);
        }
    }

    private void runProbe() {
        final String requestedNonce = nonce;
        final long requestedTimeoutMs = commandTimeoutMs;
        if (resultView != null) resultView.setText("Running app UID root probe…");
        executor.execute(() -> {
            ProbeResult result = executeProbe(requestedNonce, requestedTimeoutMs);
            if (!destroyed) {
                runOnUiThread(() -> {
                    if (resultView != null) resultView.setText(result.summary());
                });
            }
            Log.i(TAG, RESULT_MARKER + result.toJSON());
        });
    }

    private ProbeResult executeProbe(String requestedNonce, long requestedTimeoutMs) {
        int callerUID = Process.myUid();
        CommandResult callerIdentity = runCommand(
                new String[]{"/system/bin/id", "-Z"}, requestedTimeoutMs);
        String callerContext = callerIdentity.output.trim();
        CommandResult su = runCommand(
                new String[]{"/system/bin/su", "-c", "id -u"}, requestedTimeoutMs);
        String suUIDText = su.output.trim();
        Integer suUID = parseSingleUID(suUIDText);
        boolean root = su.exitCode == 0 && suUID != null && suUID == 0;
        return new ProbeResult(
                requestedNonce,
                getPackageName(),
                Process.myPid(),
                callerUID,
                callerContext,
                callerIdentity.exitCode,
                root ? "root" : "denied",
                su.exitCode,
                suUID,
                su.output.trim(),
                requestedTimeoutMs);
    }

    private static Integer parseSingleUID(String output) {
        String value = output == null ? "" : output.trim();
        if (!value.matches("[0-9]+")) return null;
        try {
            long parsed = Long.parseLong(value);
            return parsed <= Integer.MAX_VALUE ? (int) parsed : null;
        } catch (NumberFormatException ignored) {
            return null;
        }
    }

    private static CommandResult runCommand(String[] command, long timeoutMs) {
        java.lang.Process process = null;
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        int exitCode = 125;
        try {
            process = new ProcessBuilder(command).redirectErrorStream(true).start();
            if (!process.waitFor(timeoutMs, TimeUnit.MILLISECONDS)) {
                process.destroyForcibly();
                process.waitFor(500, TimeUnit.MILLISECONDS);
                append(output, "command timed out");
                return new CommandResult(124, output.toString(StandardCharsets.UTF_8.name()));
            }
            exitCode = process.exitValue();
            InputStream stream = process.getInputStream();
            byte[] buffer = new byte[4096];
            int count;
            while ((count = stream.read(buffer)) >= 0) {
                int remaining = MAX_OUTPUT_BYTES - output.size();
                if (remaining > 0) output.write(buffer, 0, Math.min(count, remaining));
            }
        } catch (IOException error) {
            append(output, error.getMessage() == null ? error.toString() : error.getMessage());
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            if (process != null) process.destroyForcibly();
            append(output, "command interrupted");
        }
        return new CommandResult(exitCode, output.toString(StandardCharsets.UTF_8));
    }

    private static void append(ByteArrayOutputStream output, String value) {
        byte[] bytes = value.getBytes(StandardCharsets.UTF_8);
        int remaining = MAX_OUTPUT_BYTES - output.size();
        if (remaining > 0) output.write(bytes, 0, Math.min(bytes.length, remaining));
    }

    private static final class CommandResult {
        final int exitCode;
        final String output;

        CommandResult(int exitCode, String output) {
            this.exitCode = exitCode;
            this.output = output == null ? "" : output;
        }
    }

    private static final class ProbeResult {
        final String nonce;
        final String packageName;
        final int pid;
        final int callerUID;
        final String callerContext;
        final int callerContextExit;
        final String status;
        final int suExit;
        final Integer suUID;
        final String suOutput;
        final long commandTimeoutMs;

        ProbeResult(String nonce, String packageName, int pid, int callerUID, String callerContext,
                int callerContextExit, String status, int suExit, Integer suUID, String suOutput,
                long commandTimeoutMs) {
            this.nonce = nonce;
            this.packageName = packageName;
            this.pid = pid;
            this.callerUID = callerUID;
            this.callerContext = callerContext;
            this.callerContextExit = callerContextExit;
            this.status = status;
            this.suExit = suExit;
            this.suUID = suUID;
            this.suOutput = suOutput == null ? "" : suOutput;
            this.commandTimeoutMs = commandTimeoutMs;
        }

        String toJSON() {
            JSONObject object = new JSONObject();
            try {
                object.put("nonce", nonce);
                object.put("package", packageName);
                object.put("pid", pid);
                object.put("caller_uid", callerUID);
                object.put("caller_context", callerContext);
                object.put("caller_context_exit", callerContextExit);
                object.put("status", status);
                object.put("su_exit", suExit);
                object.put("command_timeout_ms", commandTimeoutMs);
                if (suUID == null) object.put("su_uid", JSONObject.NULL);
                else object.put("su_uid", suUID);
                object.put("su_output", suOutput);
            } catch (JSONException impossible) {
                return "{\"status\":\"internal_error\"}";
            }
            return object.toString();
        }

        String summary() {
            return "nonce=" + nonce + "\n"
                    + "pid=" + pid + "\n"
                    + "caller UID=" + callerUID + "\n"
                    + "caller context=" + callerContext + "\n"
                    + "caller context exit=" + callerContextExit + "\n"
                    + "su status=" + status + "\n"
                    + "su exit=" + suExit + "\n"
                    + "su UID=" + (suUID == null ? "unknown" : suUID) + "\n"
                    + "command timeout ms=" + commandTimeoutMs;
        }
    }
}
