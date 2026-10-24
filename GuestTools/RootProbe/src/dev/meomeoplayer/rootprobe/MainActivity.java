// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import android.app.Activity;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.ServiceConnection;
import android.graphics.Color;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Bundle;
import android.os.IBinder;
import android.os.Process;
import android.os.RemoteException;
import android.util.Log;
import android.view.Gravity;
import android.widget.LinearLayout;
import android.widget.TextView;

import org.json.JSONException;
import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.security.MessageDigest;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

/**
 * A deliberately ordinary Android app used by the managed-root acceptance
 * flow. The host can launch this Activity, but the command below is created
 * inside this app process. That makes the broker see this app's UID and SELinux
 * peer rather than the UID of an adb shell.
 *
 * The app has no runtime permissions. The normal and own-canary modes inspect
 * only this process. The opt-in companion-canary mode binds a private target
 * service in a second same-UID process and records that boundary explicitly.
 * It emits one JSON log line per launch so the host can verify the caller UID,
 * app-side su result, and nonce belonging to one fenced guest boot.
 *
 * An explicit {@code root_probe_protocol=manager-routes} launch extra selects a
 * separate diagnostic. It opens the daemon's real filesystem LocalSocket from
 * this ordinary app UID and sends the wire protocol requests reserved for
 * MeoMeoRoot. It never sends a run command, so it cannot create a consent
 * request or obtain root as a side effect.
 */
public final class MainActivity extends Activity {
    private static final String TAG = "RootProbe";
    private static final String RESULT_MARKER = "ROOT_PROBE_RESULT ";
    private static final String PROTOCOL_RESULT_MARKER = "ROOT_PROBE_PROTOCOL_RESULT ";
    private static final int MAX_OUTPUT_BYTES = 16 * 1024;
    private static final long OUTPUT_DRAIN_TIMEOUT_MS = 500L;
    private static final long DEFAULT_COMMAND_TIMEOUT_MS = 5_000L;
    private static final long MAX_COMMAND_TIMEOUT_MS = 60_000L;
    private static final long MIN_COMMAND_TIMEOUT_MS = 1_000L;
    private static final String PROTOCOL_DIAGNOSTIC_EXTRA = "root_probe_protocol";
    private static final String MANAGER_ROUTES_DIAGNOSTIC = "manager-routes";
    private static final String PROTOCOL_TIMEOUT_EXTRA = "root_probe_protocol_timeout_ms";
    private static final long DEFAULT_PROTOCOL_TIMEOUT_MS = 2_000L;
    private static final long MIN_PROTOCOL_TIMEOUT_MS = 250L;
    private static final long MAX_PROTOCOL_TIMEOUT_MS = 5_000L;
    private static final String ROOT_SOCKET_PATH = "/dev/socket/meomeorootd";
    private static final byte PROTOCOL_VERSION = 1;
    private static final int FRAME_HEADER_BYTES = 12;
    private static final int MAX_PROTOCOL_PAYLOAD_BYTES = 1024 * 1024;
    private static final int MAX_DIAGNOSTIC_RESPONSE_BYTES = 16 * 1024;
    private static final int REQUEST_CONSENT_POLL = 4;
    private static final int REQUEST_CONSENT_DECISION = 5;
    private static final int REQUEST_CONSENT_WAIT = 6;
    private static final int REQUEST_CONTROL = 2;
    private static final int RESPONSE_OUTPUT = 1;
    private static final int RESPONSE_EXIT = 2;
    private static final int RESPONSE_STATUS = 3;
    private static final int RESPONSE_ERROR = 4;
    private static final int RESPONSE_CONSENT = 5;
    private static final byte CONTROL_STATUS = 3;
    private static final String ERROR_CONSENT_POLLING =
            "root consent polling requires the MeoMeoRoot manager\n";
    private static final String ERROR_CONSENT_WAITING =
            "root consent waiting requires the MeoMeoRoot manager\n";
    private static final String ERROR_CONSENT_DECISIONS =
            "root consent decisions require the MeoMeoRoot manager\n";
    private static final String ERROR_ROOT_CONTROL =
            "root control requires the MeoMeoRoot manager\n";
    private static final String MEMORY_MODE_EXTRA = "root_probe_memory";
    private static final String OWN_CANARY_MEMORY_MODE = "own-canary";
    private static final String COMPANION_CANARY_MEMORY_MODE = "companion-canary";
    /** Test-only launch override for the 45-second native consent window. */
    private static final String COMMAND_TIMEOUT_EXTRA =
            "root_probe_command_timeout_ms";

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private volatile boolean destroyed;
    private TextView resultView;
    private String nonce = "manual";
    private long commandTimeoutMs = DEFAULT_COMMAND_TIMEOUT_MS;
    private String protocolDiagnostic;
    private long protocolTimeoutMs = DEFAULT_PROTOCOL_TIMEOUT_MS;
    private String memoryMode;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(buildContent());
        readNonce(getIntent());
        readCommandTimeout(getIntent());
        readProtocolDiagnostic(getIntent());
        readMemoryMode(getIntent());
        runProbe();
    }

    @Override
    protected void onNewIntent(android.content.Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        readNonce(intent);
        readCommandTimeout(intent);
        readProtocolDiagnostic(intent);
        readMemoryMode(intent);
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

    private void readProtocolDiagnostic(android.content.Intent intent) {
        protocolDiagnostic = null;
        protocolTimeoutMs = DEFAULT_PROTOCOL_TIMEOUT_MS;
        if (intent == null) return;
        String requested = intent.getStringExtra(PROTOCOL_DIAGNOSTIC_EXTRA);
        if (MANAGER_ROUTES_DIAGNOSTIC.equals(requested)) {
            protocolDiagnostic = requested;
        } else if (requested != null && !requested.trim().isEmpty()) {
            Log.w(TAG, "Ignoring unknown root protocol diagnostic: " + requested);
        }
        Object rawTimeout = intent.getExtras() == null
                ? null : intent.getExtras().get(PROTOCOL_TIMEOUT_EXTRA);
        String timeoutText = rawTimeout instanceof String
                ? (String) rawTimeout
                : rawTimeout instanceof Number ? String.valueOf(rawTimeout) : null;
        if (timeoutText == null || timeoutText.trim().isEmpty()) return;
        try {
            long parsed = Long.parseLong(timeoutText.trim());
            if (parsed < MIN_PROTOCOL_TIMEOUT_MS || parsed > MAX_PROTOCOL_TIMEOUT_MS) {
                Log.w(TAG, "Ignoring out-of-range root protocol timeout: " + parsed
                        + "ms; using default " + DEFAULT_PROTOCOL_TIMEOUT_MS + "ms");
                return;
            }
            protocolTimeoutMs = parsed;
        } catch (NumberFormatException error) {
            Log.w(TAG, "Ignoring invalid root protocol timeout extra", error);
        }
    }

    private void readMemoryMode(android.content.Intent intent) {
        memoryMode = null;
        if (intent == null) return;
        String requested = intent.getStringExtra(MEMORY_MODE_EXTRA);
        if (OWN_CANARY_MEMORY_MODE.equals(requested)
                || COMPANION_CANARY_MEMORY_MODE.equals(requested)) {
            memoryMode = requested;
        } else if (requested != null && !requested.trim().isEmpty()) {
            Log.w(TAG, "Ignoring unknown root memory probe mode: " + requested);
        }
    }

    private void runProbe() {
        final String requestedNonce = nonce;
        final long requestedTimeoutMs = commandTimeoutMs;
        final String requestedDiagnostic = protocolDiagnostic;
        final long requestedProtocolTimeoutMs = protocolTimeoutMs;
        final String requestedMemoryMode = memoryMode;
        if (MANAGER_ROUTES_DIAGNOSTIC.equals(requestedDiagnostic)) {
            if (resultView != null) {
                resultView.setText("Running manager-route rejection probe…");
            }
            executor.execute(() -> {
                ProtocolDiagnosticResult result = executeManagerRouteDiagnostic(
                        requestedNonce, requestedProtocolTimeoutMs);
                if (!destroyed) {
                    runOnUiThread(() -> {
                        if (resultView != null) resultView.setText(result.summary());
                    });
                }
                Log.i(TAG, PROTOCOL_RESULT_MARKER + result.toJSON());
            });
            return;
        }
        if (OWN_CANARY_MEMORY_MODE.equals(requestedMemoryMode)) {
            if (resultView != null) {
                resultView.setText("Running own-memory canary root probe…");
            }
            executor.execute(() -> {
                ProbeResult result = executeOwnCanaryProbe(
                        requestedNonce, requestedTimeoutMs);
                if (!destroyed) {
                    runOnUiThread(() -> {
                        if (resultView != null) resultView.setText(result.summary());
                    });
                }
                Log.i(TAG, RESULT_MARKER + result.toJSON());
            });
            return;
        }
        if (COMPANION_CANARY_MEMORY_MODE.equals(requestedMemoryMode)) {
            if (resultView != null) {
                resultView.setText("Running same-UID cross-process canary root probe…");
            }
            executor.execute(() -> {
                ProbeResult result = executeCompanionCanaryProbe(
                        requestedNonce, requestedTimeoutMs);
                if (!destroyed) {
                    runOnUiThread(() -> {
                        if (resultView != null) resultView.setText(result.summary());
                    });
                }
                Log.i(TAG, RESULT_MARKER + result.toJSON());
            });
            return;
        }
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

    /**
     * Runs exactly one app-facing su request. The command prints its UID and
     * then reads the 32-byte native canary from this same app PID. Keeping both
     * operations in one connection is required for Allow once: a second su
     * invocation would correctly create a second consent request.
     */
    private ProbeResult executeOwnCanaryProbe(String requestedNonce, long requestedTimeoutMs) {
        final int callerUID = Process.myUid();
        final int callerPID = Process.myPid();
        CommandResult callerIdentity = runCommand(
                new String[]{"/system/bin/id", "-Z"}, requestedTimeoutMs);
        String callerContext = callerIdentity.output.trim();

        OwnCanaryResult memory = null;
        CommandResult su = null;
        Integer suUID = null;
        String suOutput = "";
        String status = "probe_failed";

        try {
            long address = OwnCanary.initialize();
            byte[] expected = OwnCanary.marker();
            int length = OwnCanary.length();
            boolean nativeIntactBefore = address > 0 && OwnCanary.intact();
            if (address <= 0 || length != OwnCanaryCommand.CANARY_BYTES
                    || expected == null || expected.length != length
                    || !nativeIntactBefore) {
                memory = OwnCanaryResult.setupFailed(
                        callerPID, "native canary allocation or bounds validation failed");
                su = new CommandResult(125, memory.reason);
            } else {
                String command = OwnCanaryCommand.build(callerPID, address);
                su = runCommand(
                        new String[]{"/system/bin/su", "-c", command}, requestedTimeoutMs);
                suUID = parseUIDPrefix(su.outputBytes);
                boolean root = su.exitCode == 0 && suUID != null && suUID == 0;
                if (!root) {
                    boolean consentTimedOut = isConsentTimeout(su);
                    boolean commandTimedOut = isLocalCommandTimeout(su);
                    status = commandTimedOut ? "authorization_state_unknown" : "denied";
                    String reason = consentTimedOut
                            ? "app-facing su consent expired without a decision"
                            : commandTimedOut
                            ? "app-facing su deadline expired; authorization state is unknown"
                            : "app-facing su did not return UID 0; canary read was not attempted";
                    memory = OwnCanaryResult.notAttempted(
                            callerPID, address, expected, reason, consentTimedOut,
                            commandTimedOut,
                            OwnCanary.intact());
                } else {
                    byte[] returned;
                    try {
                        returned = OwnCanaryCommand.parse(su.outputBytes);
                    } catch (IllegalArgumentException error) {
                        returned = new byte[0];
                    }
                    boolean processStillSelf = Process.myPid() == callerPID;
                    boolean nativeIntact = OwnCanary.intact();
                    boolean markerMatch = Arrays.equals(expected, returned);
                    boolean complete = processStillSelf && nativeIntact && markerMatch
                            && su.outputDrainComplete;
                    status = "root";
                    // The successful command contains raw canary bytes after
                    // the UID line. Keep the app-facing result log textual;
                    // the exact read is represented by marker_match and its
                    // SHA-256 instead of embedding binary data in JSON.
                    memory = new OwnCanaryResult(
                            complete ? "complete" : "failed",
                            complete ? "" : "self PID, native page, or marker validation failed",
                            "app-facing-su",
                            callerPID,
                            address,
                            expected.length,
                            processStillSelf,
                            nativeIntact,
                            markerMatch,
                            sha256(expected));
                }
            }
        } catch (LinkageError error) {
            memory = OwnCanaryResult.setupFailed(
                    callerPID, "native canary library unavailable: " + error.getClass().getSimpleName());
            su = new CommandResult(125, memory.reason);
        } catch (RuntimeException error) {
            memory = OwnCanaryResult.setupFailed(
                    callerPID, "native canary setup failed: " + error.getClass().getSimpleName());
            su = new CommandResult(125, memory.reason);
        }

        if (su == null) {
            su = new CommandResult(125, "own-canary su request was not created");
        }
        if (status.equals("probe_failed") && suUID != null && suUID == 0) {
            status = "root";
        }
        boolean ownComplete = memory != null && "complete".equals(memory.status);
        boolean ownConsentTimedOut = isConsentTimeout(su);
        boolean ownCommandTimedOut = isLocalCommandTimeout(su);
        suOutput = MemoryProbeOutput.own(
                su == null ? "" : su.output,
                su == null ? 125 : su.exitCode,
                suUID,
                ownConsentTimedOut,
                ownCommandTimedOut,
                ownComplete);
        return new ProbeResult(
                requestedNonce,
                getPackageName(),
                callerPID,
                callerUID,
                callerContext,
                callerIdentity.exitCode,
                status,
                su.exitCode,
                suUID,
                suOutput,
                requestedTimeoutMs,
                memory,
                null,
                su.cleanupStatus);
    }

    /**
     * Runs the opt-in same-UID cross-process canary diagnostic. The companion
     * service supplies the target PID/address through a private Binder; no
     * target identity or shell fragment is accepted from the launch Intent.
     */
    private ProbeResult executeCompanionCanaryProbe(
            String requestedNonce, long requestedTimeoutMs) {
        final int callerUID = Process.myUid();
        final int callerPID = Process.myPid();
        CommandResult callerIdentity = runCommand(
                new String[]{"/system/bin/id", "-Z"}, requestedTimeoutMs);
        String callerContext = callerIdentity.output.trim();

        CompanionCanaryService.Endpoint target = null;
        CompanionBinding binding = null;
        boolean bound = false;
        CompanionCanaryResult memory = null;
        CommandResult su = null;
        Integer suUID = null;
        String suOutput = "";
        String status = "probe_failed";
        int targetPID = 0;
        int targetUID = 0;
        boolean targetAliveBefore = false;
        boolean targetAliveAfter = false;
        boolean targetNativeIntact = false;
        String markerSHA256 = "unavailable";
        String returnedSHA256 = "unavailable";
        String targetProcess = "unavailable";
        int binderCallerUID = -1;
        String companionCleanupStatus = "not-attempted";

        try {
            binding = new CompanionBinding();
            Intent intent = new Intent(this, CompanionCanaryService.class);
            bound = bindService(intent, binding, Context.BIND_AUTO_CREATE);
            if (!bound) {
                throw new IllegalStateException("private companion service could not bind");
            }
            long bindTimeoutMs = Math.min(requestedTimeoutMs, MAX_COMMAND_TIMEOUT_MS);
            if (!binding.connected.await(bindTimeoutMs, TimeUnit.MILLISECONDS)
                    || !binding.isUsable()) {
                throw new IllegalStateException("private companion service did not connect");
            }
            target = binding.requireBinder();
            CompanionCanaryService.Snapshot snapshot = target.snapshot();
            targetPID = snapshot.pid;
            targetUID = snapshot.uid;
            targetProcess = snapshot.processName;
            binderCallerUID = snapshot.binderCallerUID;
            markerSHA256 = snapshot.markerSHA256;
            targetAliveBefore = snapshot.ready && snapshot.intact;
            targetNativeIntact = snapshot.intact;
            if (!binding.isUsable()
                    || !snapshot.ready || !snapshot.intact
                    || snapshot.pid <= 0
                    || snapshot.pid == callerPID
                    || snapshot.uid != callerUID
                    || snapshot.binderCallerUID != callerUID
                    || !CompanionCanaryService.PROCESS_NAME.equals(snapshot.processName)
                    || snapshot.address <= 0
                    || !isSHA256(snapshot.markerSHA256)) {
                throw new IllegalStateException(
                        "private companion metadata failed bounded validation");
            }

            String command = CompanionCanaryCommand.build(snapshot.pid, snapshot.address);
            su = runCommand(
                    new String[]{"/system/bin/su", "-c", command}, requestedTimeoutMs);
            suUID = parseUIDPrefix(su.outputBytes);
            boolean root = su.exitCode == 0 && suUID != null && suUID == 0;
            if (!binding.isUsable()) {
                throw new RemoteException("private companion service disconnected after read");
            }
            CompanionCanaryService.Snapshot afterSnapshot = target.snapshot();
            targetAliveAfter = afterSnapshot.ready && afterSnapshot.intact;
            targetNativeIntact = afterSnapshot.intact;
            if (!targetProcess.equals(afterSnapshot.processName)
                    || afterSnapshot.pid != targetPID
                    || afterSnapshot.uid != targetUID
                    || afterSnapshot.binderCallerUID != callerUID) {
                throw new RemoteException("private companion identity changed after read");
            }
            if (!root) {
                boolean consentTimedOut = isConsentTimeout(su);
                boolean commandTimedOut = isLocalCommandTimeout(su);
                status = commandTimedOut ? "authorization_state_unknown" : "denied";
                memory = CompanionCanaryResult.notAttempted(
                        targetPID,
                        targetUID,
                        targetProcess,
                        binderCallerUID,
                        markerSHA256,
                        targetAliveBefore,
                        targetAliveAfter,
                        targetNativeIntact,
                        consentTimedOut,
                        commandTimedOut,
                        consentTimedOut
                                ? "app-facing su consent expired without a decision"
                                : commandTimedOut
                                ? "app-facing su deadline expired; authorization state is unknown"
                                : "app-facing su did not return UID 0; canary read was not attempted");
            } else {
                byte[] returned;
                try {
                    returned = CompanionCanaryCommand.parse(su.outputBytes);
                } catch (IllegalArgumentException error) {
                    returned = new byte[0];
                }
                if (returned.length == CompanionCanaryCommand.CANARY_BYTES) {
                    returnedSHA256 = sha256(returned);
                }
                boolean processStillReader = Process.myPid() == callerPID;
                boolean markerMatch = markerSHA256.equals(returnedSHA256);
                boolean complete = processStillReader
                        && targetPID != callerPID
                        && targetAliveBefore
                        && targetAliveAfter
                        && targetNativeIntact
                        && returned.length == CompanionCanaryCommand.CANARY_BYTES
                        && markerMatch
                        && su.outputDrainComplete;
                status = "root";
                suOutput = complete
                        ? "uid=0;companion-canary=matched"
                        : "uid=0;companion-canary=invalid";
                memory = new CompanionCanaryResult(
                        complete ? "complete" : "failed",
                        complete ? "" : "reader, target, page, or marker validation failed",
                        targetPID,
                        targetUID,
                        targetProcess,
                        binderCallerUID,
                        markerSHA256,
                        returnedSHA256,
                        targetAliveBefore,
                        targetAliveAfter,
                        targetNativeIntact,
                        markerMatch,
                        false,
                        false,
                        "unavailable");
            }
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            status = "probe_failed";
            memory = CompanionCanaryResult.setupFailed(
                    targetPID, targetUID, targetProcess, binderCallerUID,
                    markerSHA256, "companion service wait was interrupted");
            su = new CommandResult(125, memory.reason);
        } catch (RemoteException error) {
            status = "probe_failed";
            memory = CompanionCanaryResult.setupFailed(
                    targetPID, targetUID, targetProcess, binderCallerUID,
                    markerSHA256, "companion service disconnected");
            su = new CommandResult(125, memory.reason);
        } catch (LinkageError | RuntimeException error) {
            status = "probe_failed";
            memory = CompanionCanaryResult.setupFailed(
                    targetPID, targetUID, targetProcess, binderCallerUID,
                    markerSHA256, "companion canary setup failed: "
                            + error.getClass().getSimpleName());
            su = new CommandResult(125, memory.reason);
        } finally {
            if (target != null && binding != null && binding.isUsable()) {
                try {
                    target.releaseMarker();
                    companionCleanupStatus = "marker-release-confirmed";
                } catch (RemoteException | RuntimeException | LinkageError ignored) {
                    companionCleanupStatus = "marker-release-failed";
                }
            } else if (target != null) {
                companionCleanupStatus = "marker-release-unverified-binding-lost";
            } else {
                companionCleanupStatus = "marker-not-allocated";
            }
            if (bound && binding != null) {
                try {
                    unbindService(binding);
                } catch (IllegalArgumentException ignored) {
                    // The service may already have disconnected after a
                    // bounded failure; no result is upgraded by cleanup.
                }
            }
        }

        if (su == null) {
            su = new CommandResult(125, "companion-canary su request was not created");
        }
        if (memory == null) {
            memory = CompanionCanaryResult.setupFailed(
                    targetPID, targetUID, targetProcess, binderCallerUID,
                    markerSHA256, "companion-canary result was not created");
        }
        boolean companionComplete = memory != null && "complete".equals(memory.status);
        boolean companionConsentTimedOut = isConsentTimeout(su);
        boolean companionCommandTimedOut = isLocalCommandTimeout(su);
        suOutput = MemoryProbeOutput.companion(
                su == null ? "" : su.output,
                su == null ? 125 : su.exitCode,
                suUID,
                companionConsentTimedOut,
                companionCommandTimedOut,
                companionComplete);
        memory = memory.withCleanupStatus(companionCleanupStatus);
        return new ProbeResult(
                requestedNonce,
                getPackageName(),
                callerPID,
                callerUID,
                callerContext,
                callerIdentity.exitCode,
                status,
                su.exitCode,
                suUID,
                suOutput,
                requestedTimeoutMs,
                null,
                memory,
                su.cleanupStatus);
    }

    private static boolean isSHA256(String value) {
        return value != null && value.matches("[0-9a-f]{64}");
    }

    private static boolean isConsentTimeout(CommandResult result) {
        if (result == null) return false;
        return CommandTimeoutClassifier.isDaemonConsentExpiry(result.output);
    }

    private static boolean isLocalCommandTimeout(CommandResult result) {
        return result != null && result.localTimeout;
    }

    private static final class CompanionBinding implements ServiceConnection {
        final CountDownLatch connected = new CountDownLatch(1);
        volatile CompanionCanaryService.Endpoint binder;
        volatile boolean disconnected = true;

        @Override
        public void onServiceConnected(ComponentName name, IBinder service) {
            try {
                binder = CompanionCanaryService.endpoint(service);
                disconnected = binder == null;
            } catch (RemoteException | RuntimeException error) {
                binder = null;
                disconnected = true;
            }
            connected.countDown();
        }

        @Override
        public void onServiceDisconnected(ComponentName name) {
            binder = null;
            disconnected = true;
            connected.countDown();
        }

        @Override
        public void onBindingDied(ComponentName name) {
            binder = null;
            disconnected = true;
            connected.countDown();
        }

        @Override
        public void onNullBinding(ComponentName name) {
            binder = null;
            disconnected = true;
            connected.countDown();
        }

        boolean isUsable() {
            return !disconnected && binder != null;
        }

        CompanionCanaryService.Endpoint requireBinder() throws RemoteException {
            CompanionCanaryService.Endpoint value = binder;
            if (disconnected || value == null) {
                throw new RemoteException("private companion service is disconnected");
            }
            return value;
        }
    }

    private static Integer parseUIDPrefix(byte[] output) {
        if (output == null || output.length < 2) return null;
        int lineEnd = -1;
        for (int index = 0; index < output.length; index++) {
            if (output[index] == '\n') {
                lineEnd = index;
                break;
            }
        }
        if (lineEnd <= 0) return null;
        return parseSingleUID(new String(output, 0, lineEnd, StandardCharsets.UTF_8));
    }

    private static String sha256(byte[] value) {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(value);
            StringBuilder output = new StringBuilder(digest.length * 2);
            for (byte item : digest) {
                output.append(String.format("%02x", item & 0xff));
            }
            return output.toString();
        } catch (Exception error) {
            return "unavailable";
        }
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
                boolean terminated = process.waitFor(500, TimeUnit.MILLISECONDS);
                String cleanupStatus = cleanupProcess(process, true, terminated);
                append(output, "command timed out");
                return new CommandResult(124, output.toByteArray(), cleanupStatus,
                        true, false);
            }
            exitCode = process.exitValue();
            BoundedCommandOutput.Result drained = BoundedCommandOutput.drain(
                    process.getInputStream(), OUTPUT_DRAIN_TIMEOUT_MS, MAX_OUTPUT_BYTES);
            output.write(drained.bytes, 0, drained.bytes.length);
            String cleanupStatus = cleanupProcess(process, false, true)
                    + drainStatus(drained);
            return new CommandResult(exitCode, output.toByteArray(), cleanupStatus,
                    false, drained.complete());
        } catch (IOException error) {
            append(output, error.getMessage() == null ? error.toString() : error.getMessage());
            return new CommandResult(exitCode, output.toByteArray(),
                    cleanupProcess(process, false, false), false, false);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            boolean terminated = false;
            if (process != null) {
                process.destroyForcibly();
                try {
                    terminated = process.waitFor(500, TimeUnit.MILLISECONDS);
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                }
            }
            append(output, "command interrupted");
            return new CommandResult(125, output.toByteArray(),
                    cleanupProcess(process, true, terminated), true, false);
        }
    }

    private static String drainStatus(BoundedCommandOutput.Result result) {
        if (result.timedOut) return ";output-drain-timeout";
        if (result.truncated) return ";output-truncated";
        if (!result.complete()) return ";output-drain-failed";
        return ";output-drained";
    }

    private static String cleanupProcess(java.lang.Process process, boolean timedOut,
            boolean terminated) {
        if (process == null) return "not-started";
        boolean streamsClosed = close(process.getInputStream())
                & close(process.getOutputStream())
                & close(process.getErrorStream());
        if (!timedOut) {
            return streamsClosed ? "streams-closed" : "streams-close-failed";
        }
        String processState = terminated
                ? "process-destroyed" : "process-destroy-requested";
        String streamState = streamsClosed
                ? "streams-closed" : "streams-close-failed";
        return "timed-out;" + processState + ";" + streamState
                + ";descendants-unverified";
    }

    private static boolean close(Closeable stream) {
        try {
            stream.close();
            return true;
        } catch (IOException error) {
            return false;
        }
    }

    private static void append(ByteArrayOutputStream output, String value) {
        byte[] bytes = value.getBytes(StandardCharsets.UTF_8);
        int remaining = MAX_OUTPUT_BYTES - output.size();
        if (remaining > 0) output.write(bytes, 0, Math.min(bytes.length, remaining));
    }

    /**
     * Sends only manager-owned request types over the daemon's real socket.
     * This is deliberately separate from the normal {@code su -c} probe: an
     * ordinary app must be able to demonstrate that it cannot poll, wait,
     * decide or control the root manager queue, without creating a root
     * consent dialog of its own.
     */
    private ProtocolDiagnosticResult executeManagerRouteDiagnostic(
            String requestedNonce, long timeoutMs) {
        List<ProtocolRouteResult> routes = new ArrayList<>();
        routes.add(runProtocolRoute("consent-poll", REQUEST_CONSENT_POLL,
                new byte[0], ERROR_CONSENT_POLLING, timeoutMs));
        routes.add(runProtocolRoute("consent-wait", REQUEST_CONSENT_WAIT,
                new byte[0], ERROR_CONSENT_WAITING, timeoutMs));
        routes.add(runProtocolRoute("consent-decision", REQUEST_CONSENT_DECISION,
                forgedDecisionPayload(), ERROR_CONSENT_DECISIONS, timeoutMs));
        routes.add(runProtocolRoute("control-status", REQUEST_CONTROL,
                new byte[]{CONTROL_STATUS}, ERROR_ROOT_CONTROL, timeoutMs));
        boolean allRejected = true;
        for (ProtocolRouteResult route : routes) {
            allRejected &= route.rejected;
        }
        return new ProtocolDiagnosticResult(
                requestedNonce,
                getPackageName(),
                Process.myPid(),
                Process.myUid(),
                timeoutMs,
                allRejected ? "manager_routes_rejected" : "manager_route_probe_failed",
                routes);
    }

    private static byte[] forgedDecisionPayload() {
        // The daemon authenticates the peer before validating this payload.
        // Use a nonzero request ID and allow-always value to exercise the
        // manager-only decision route without targeting a real pending record.
        byte[] payload = new byte[16];
        putLongLittleEndian(payload, 0, 0x0102030405060708L);
        payload[8] = 2; // ConsentDecision::kAllowAlways.
        return payload;
    }

    private ProtocolRouteResult runProtocolRoute(String route, int requestType,
            byte[] payload, String expectedError, long timeoutMs) {
        long started = System.nanoTime();
        LocalSocket socket = new LocalSocket();
        try {
            socket.setSoTimeout((int) timeoutMs);
            socket.connect(new LocalSocketAddress(
                    ROOT_SOCKET_PATH, LocalSocketAddress.Namespace.FILESYSTEM));
            OutputStream output = socket.getOutputStream();
            output.write(makeFrame(requestType, payload));
            output.flush();
            ProtocolResponse response = readProtocolResponse(socket.getInputStream());
            long elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
            // Compare the complete route-specific daemon response. A broad
            // substring match could turn an unexpected protocol error into a
            // false pass if a future error message happens to contain the same
            // phrase.
            boolean rejected = response.kind == RESPONSE_ERROR
                    && expectedError.equals(response.text);
            String status = rejected ? "rejected" : response.kind == RESPONSE_ERROR
                    ? "policy_or_protocol_error" : "unexpected_response";
            return new ProtocolRouteResult(route, requestType, status, rejected,
                    response.kind, response.exitCode, response.text, elapsed);
        } catch (IOException error) {
            long elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
            return new ProtocolRouteResult(route, requestType, "transport_error", false,
                    0, 125, error.getClass().getSimpleName() + ": " + error.getMessage(),
                    elapsed);
        } finally {
            try {
                socket.close();
            } catch (IOException ignored) {
                // The diagnostic result already records the protocol outcome.
            }
        }
    }

    private static byte[] makeFrame(int requestType, byte[] payload) {
        if (payload.length > MAX_PROTOCOL_PAYLOAD_BYTES) {
            throw new IllegalArgumentException("diagnostic payload is too large");
        }
        byte[] frame = new byte[FRAME_HEADER_BYTES + payload.length];
        frame[0] = 'M';
        frame[1] = 'M';
        frame[2] = 'R';
        frame[3] = 'P';
        frame[4] = PROTOCOL_VERSION;
        frame[5] = (byte) requestType;
        // frame[6..7] are the reserved little-endian uint16 and remain zero.
        putIntLittleEndian(frame, 8, payload.length);
        System.arraycopy(payload, 0, frame, FRAME_HEADER_BYTES, payload.length);
        return frame;
    }

    private static ProtocolResponse readProtocolResponse(InputStream input) throws IOException {
        byte[] header = new byte[FRAME_HEADER_BYTES];
        for (int frameCount = 0; frameCount < 16; frameCount++) {
            readFully(input, header, 0, header.length);
            if (header[0] != 'M' || header[1] != 'M' || header[2] != 'R' || header[3] != 'P'
                    || header[4] != PROTOCOL_VERSION || header[6] != 0 || header[7] != 0) {
                throw new IOException("invalid MeoMeo root response header");
            }
            int payloadSize = readIntLittleEndian(header, 8);
            if (payloadSize < 0 || payloadSize > MAX_PROTOCOL_PAYLOAD_BYTES) {
                throw new IOException("invalid MeoMeo root response payload size");
            }
            if (payloadSize > MAX_DIAGNOSTIC_RESPONSE_BYTES) {
                throw new IOException("diagnostic response payload exceeded bound");
            }
            byte[] payload = new byte[payloadSize];
            readFully(input, payload, 0, payload.length);
            int responseType = header[5] & 0xff;
            if (responseType == RESPONSE_ERROR) {
                return new ProtocolResponse(responseType, 125,
                        new String(payload, StandardCharsets.UTF_8));
            }
            if (responseType == RESPONSE_EXIT) {
                if (payload.length != 4) {
                    throw new IOException("invalid MeoMeo root exit payload");
                }
                return new ProtocolResponse(responseType, readIntLittleEndian(payload, 0), "");
            }
            // A manager-only diagnostic should never receive output, status or
            // consent data. Continue reading a bounded number of frames so a
            // malformed peer cannot make this probe wait indefinitely.
        }
        throw new IOException("too many MeoMeo root response frames");
    }

    private static void readFully(InputStream input, byte[] destination, int offset, int length)
            throws IOException {
        int cursor = offset;
        while (cursor < offset + length) {
            int count = input.read(destination, cursor, offset + length - cursor);
            if (count < 0) throw new IOException("unexpected EOF from MeoMeo root daemon");
            if (count == 0) continue;
            cursor += count;
        }
    }

    private static void putIntLittleEndian(byte[] target, int offset, int value) {
        target[offset] = (byte) value;
        target[offset + 1] = (byte) (value >>> 8);
        target[offset + 2] = (byte) (value >>> 16);
        target[offset + 3] = (byte) (value >>> 24);
    }

    private static void putLongLittleEndian(byte[] target, int offset, long value) {
        for (int index = 0; index < 8; index++) {
            target[offset + index] = (byte) (value >>> (index * 8));
        }
    }

    private static int readIntLittleEndian(byte[] source, int offset) {
        return (source[offset] & 0xff)
                | ((source[offset + 1] & 0xff) << 8)
                | ((source[offset + 2] & 0xff) << 16)
                | ((source[offset + 3] & 0xff) << 24);
    }

    private static final class CommandResult {
        final int exitCode;
        final String output;
        final byte[] outputBytes;
        final String cleanupStatus;
        final boolean localTimeout;
        final boolean outputDrainComplete;

        CommandResult(int exitCode, String output) {
            this(exitCode, output == null
                    ? new byte[0] : output.getBytes(StandardCharsets.UTF_8), "not-recorded",
                    false, true);
        }

        CommandResult(int exitCode, byte[] outputBytes) {
            this(exitCode, outputBytes, "not-recorded", false, true);
        }

        CommandResult(int exitCode, byte[] outputBytes, String cleanupStatus) {
            this(exitCode, outputBytes, cleanupStatus, false, true);
        }

        CommandResult(int exitCode, byte[] outputBytes, String cleanupStatus,
                boolean localTimeout, boolean outputDrainComplete) {
            this.exitCode = exitCode;
            this.outputBytes = outputBytes == null
                    ? new byte[0] : Arrays.copyOf(outputBytes, outputBytes.length);
            this.output = new String(this.outputBytes, StandardCharsets.UTF_8);
            this.cleanupStatus = cleanupStatus == null ? "unavailable" : cleanupStatus;
            this.localTimeout = localTimeout;
            this.outputDrainComplete = outputDrainComplete;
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
        final String suCleanupStatus;
        final long commandTimeoutMs;
        final OwnCanaryResult ownCanary;
        final CompanionCanaryResult companionCanary;

        ProbeResult(String nonce, String packageName, int pid, int callerUID, String callerContext,
                int callerContextExit, String status, int suExit, Integer suUID, String suOutput,
                long commandTimeoutMs) {
            this(nonce, packageName, pid, callerUID, callerContext, callerContextExit, status,
                    suExit, suUID, suOutput, commandTimeoutMs, null, null);
        }

        ProbeResult(String nonce, String packageName, int pid, int callerUID, String callerContext,
                int callerContextExit, String status, int suExit, Integer suUID, String suOutput,
                long commandTimeoutMs, OwnCanaryResult ownCanary) {
            this(nonce, packageName, pid, callerUID, callerContext, callerContextExit, status,
                    suExit, suUID, suOutput, commandTimeoutMs, ownCanary, null);
        }

        ProbeResult(String nonce, String packageName, int pid, int callerUID, String callerContext,
                int callerContextExit, String status, int suExit, Integer suUID, String suOutput,
                long commandTimeoutMs, OwnCanaryResult ownCanary,
                CompanionCanaryResult companionCanary) {
            this(nonce, packageName, pid, callerUID, callerContext, callerContextExit, status,
                    suExit, suUID, suOutput, commandTimeoutMs, ownCanary, companionCanary,
                    "not-recorded");
        }

        ProbeResult(String nonce, String packageName, int pid, int callerUID, String callerContext,
                int callerContextExit, String status, int suExit, Integer suUID, String suOutput,
                long commandTimeoutMs, OwnCanaryResult ownCanary,
                CompanionCanaryResult companionCanary, String suCleanupStatus) {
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
            this.suCleanupStatus = suCleanupStatus == null ? "unavailable" : suCleanupStatus;
            this.commandTimeoutMs = commandTimeoutMs;
            this.ownCanary = ownCanary;
            this.companionCanary = companionCanary;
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
                object.put("su_cleanup_status", suCleanupStatus);
                if (ownCanary != null) {
                    ownCanary.writeJSON(object);
                }
                if (companionCanary != null) {
                    companionCanary.writeJSON(object);
                }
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
                    + "command timeout ms=" + commandTimeoutMs
                    + (ownCanary == null ? "" : "\n" + ownCanary.summary())
                    + (companionCanary == null ? "" : "\n" + companionCanary.summary());
        }
    }

    private static final class OwnCanaryResult {
        final String status;
        final String reason;
        final String via;
        final int targetPID;
        final long address;
        final int bytes;
        final boolean targetSelf;
        final boolean nativeIntact;
        final boolean markerMatch;
        final String markerSHA256;
        final boolean timedOut;
        final boolean commandTimedOut;

        OwnCanaryResult(String status, String reason, String via, int targetPID, long address,
                int bytes, boolean targetSelf, boolean nativeIntact, boolean markerMatch,
                String markerSHA256) {
            this(status, reason, via, targetPID, address, bytes, targetSelf, nativeIntact,
                    markerMatch, markerSHA256, false, false);
        }

        OwnCanaryResult(String status, String reason, String via, int targetPID, long address,
                int bytes, boolean targetSelf, boolean nativeIntact, boolean markerMatch,
                String markerSHA256, boolean timedOut, boolean commandTimedOut) {
            this.status = status;
            this.reason = reason == null ? "" : reason;
            this.via = via;
            this.targetPID = targetPID;
            this.address = address;
            this.bytes = bytes;
            this.targetSelf = targetSelf;
            this.nativeIntact = nativeIntact;
            this.markerMatch = markerMatch;
            this.markerSHA256 = markerSHA256 == null ? "unavailable" : markerSHA256;
            this.timedOut = timedOut;
            this.commandTimedOut = commandTimedOut;
        }

        static OwnCanaryResult setupFailed(int targetPID, String reason) {
            return new OwnCanaryResult(
                    "setup_failed", reason, "app-facing-su", targetPID, 0, 0,
                    false, false, false, "unavailable");
        }

        static OwnCanaryResult notAttempted(int targetPID, long address, byte[] expected,
                String reason, boolean consentTimedOut, boolean commandTimedOut,
                boolean nativeIntact) {
            return new OwnCanaryResult(
                    consentTimedOut ? "timeout"
                            : commandTimedOut ? "authorization_state_unknown" : "not_attempted",
                    reason, "app-facing-su",
                    targetPID, address, expected == null ? 0 : expected.length,
                    targetPID == Process.myPid(), nativeIntact, false,
                    expected == null ? "unavailable" : sha256(expected), consentTimedOut,
                    commandTimedOut);
        }

        void writeJSON(JSONObject object) throws JSONException {
            object.put("memory_mode", "own-canary");
            object.put("memory_status", status);
            object.put("memory_reason", reason);
            object.put("memory_read_via", via);
            object.put("memory_target_pid", targetPID);
            object.put("memory_target_self", targetSelf);
            object.put("memory_address", address == 0
                    ? JSONObject.NULL : "0x" + Long.toHexString(address));
            object.put("memory_bytes", bytes);
            object.put("memory_native_intact", nativeIntact);
            object.put("memory_marker_match", markerMatch);
            object.put("memory_marker_sha256", markerSHA256);
            object.put("memory_timed_out", timedOut);
            object.put("memory_command_timed_out", commandTimedOut);
        }

        String summary() {
            return "memory status=" + status
                    + " via=" + via
                    + " target self=" + targetSelf
                    + " bytes=" + bytes
                    + " marker match=" + markerMatch;
        }
    }

    private static final class CompanionCanaryResult {
        final String status;
        final String reason;
        final int targetPID;
        final int targetUID;
        final String targetProcess;
        final int binderCallerUID;
        final String markerSHA256;
        final String returnedSHA256;
        final boolean targetAliveBefore;
        final boolean targetAliveAfter;
        final boolean nativeIntact;
        final boolean markerMatch;
        final boolean timedOut;
        final boolean commandTimedOut;
        final String cleanupStatus;

        CompanionCanaryResult(String status, String reason, int targetPID, int targetUID,
                String targetProcess, int binderCallerUID, String markerSHA256,
                String returnedSHA256,
                boolean targetAliveBefore, boolean targetAliveAfter, boolean nativeIntact,
                boolean markerMatch, boolean timedOut, boolean commandTimedOut,
                String cleanupStatus) {
            this.status = status;
            this.reason = reason == null ? "" : reason;
            this.targetPID = targetPID;
            this.targetUID = targetUID;
            this.targetProcess = targetProcess == null ? "unavailable" : targetProcess;
            this.binderCallerUID = binderCallerUID;
            this.markerSHA256 = markerSHA256 == null ? "unavailable" : markerSHA256;
            this.returnedSHA256 = returnedSHA256 == null ? "unavailable" : returnedSHA256;
            this.targetAliveBefore = targetAliveBefore;
            this.targetAliveAfter = targetAliveAfter;
            this.nativeIntact = nativeIntact;
            this.markerMatch = markerMatch;
            this.timedOut = timedOut;
            this.commandTimedOut = commandTimedOut;
            this.cleanupStatus = cleanupStatus == null ? "unavailable" : cleanupStatus;
        }

        static CompanionCanaryResult setupFailed(int targetPID, int targetUID,
                String targetProcess, int binderCallerUID, String markerSHA256, String reason) {
            return new CompanionCanaryResult(
                    "setup_failed", reason, targetPID, targetUID, targetProcess,
                    binderCallerUID, markerSHA256, "unavailable", false, false,
                    false, false, false, false, "unavailable");
        }

        static CompanionCanaryResult notAttempted(int targetPID, int targetUID,
                String targetProcess, int binderCallerUID, String markerSHA256,
                boolean targetAliveBefore,
                boolean targetAliveAfter, boolean nativeIntact, boolean consentTimedOut,
                boolean commandTimedOut,
                String reason) {
            return new CompanionCanaryResult(
                    consentTimedOut ? "timeout"
                            : commandTimedOut ? "authorization_state_unknown" : "not_attempted",
                    reason,
                    targetPID,
                    targetUID,
                    targetProcess,
                    binderCallerUID,
                    markerSHA256,
                    "unavailable",
                    targetAliveBefore,
                    targetAliveAfter,
                    nativeIntact,
                    false,
                    consentTimedOut,
                    commandTimedOut,
                    "unavailable");
        }

        CompanionCanaryResult withCleanupStatus(String value) {
            return new CompanionCanaryResult(
                    status,
                    reason,
                    targetPID,
                    targetUID,
                    targetProcess,
                    binderCallerUID,
                    markerSHA256,
                    returnedSHA256,
                    targetAliveBefore,
                    targetAliveAfter,
                    nativeIntact,
                    markerMatch,
                    timedOut,
                    commandTimedOut,
                    value);
        }

        void writeJSON(JSONObject object) throws JSONException {
            object.put("memory_mode", "companion-canary");
            object.put("memory_status", status);
            object.put("memory_reason", reason);
            object.put("memory_read_via", "app-facing-su");
            object.put("memory_target_pid", targetPID);
            object.put("memory_target_uid", targetUID);
            object.put("memory_target_process", targetProcess);
            object.put("memory_binder_descriptor", CompanionCanaryService.DESCRIPTOR);
            object.put("memory_binder_caller_uid", binderCallerUID);
            object.put("memory_target_self", false);
            object.put("memory_marker_source", "target-secure-random");
            object.put("memory_target_alive_before", targetAliveBefore);
            object.put("memory_target_alive_after", targetAliveAfter);
            object.put("memory_bytes", CompanionCanaryCommand.CANARY_BYTES);
            object.put("memory_native_intact", nativeIntact);
            object.put("memory_marker_match", markerMatch);
            object.put("memory_marker_sha256", markerSHA256);
            object.put("memory_returned_sha256", returnedSHA256);
            object.put("memory_timed_out", timedOut);
            object.put("memory_command_timed_out", commandTimedOut);
            object.put("memory_cleanup_status", cleanupStatus);
        }

        String summary() {
            return "memory mode=same-uid-cross-process"
                    + " status=" + status
                    + " target pid=" + targetPID
                    + " marker match=" + markerMatch;
        }
    }

    private static final class ProtocolResponse {
        final int kind;
        final int exitCode;
        final String text;

        ProtocolResponse(int kind, int exitCode, String text) {
            this.kind = kind;
            this.exitCode = exitCode;
            this.text = text == null ? "" : text;
        }
    }

    private static final class ProtocolRouteResult {
        final String route;
        final int requestType;
        final String status;
        final boolean rejected;
        final int responseType;
        final int exitCode;
        final String responseText;
        final long elapsedMs;

        ProtocolRouteResult(String route, int requestType, String status, boolean rejected,
                int responseType, int exitCode, String responseText, long elapsedMs) {
            this.route = route;
            this.requestType = requestType;
            this.status = status;
            this.rejected = rejected;
            this.responseType = responseType;
            this.exitCode = exitCode;
            this.responseText = responseText == null ? "" : responseText;
            this.elapsedMs = elapsedMs;
        }

        JSONObject toJSON() throws JSONException {
            JSONObject object = new JSONObject();
            object.put("route", route);
            object.put("request_type", requestType);
            object.put("status", status);
            object.put("rejected", rejected);
            object.put("response_type", responseType);
            object.put("exit_code", exitCode);
            object.put("response_text", responseText);
            object.put("elapsed_ms", elapsedMs);
            return object;
        }
    }

    private static final class ProtocolDiagnosticResult {
        final String nonce;
        final String packageName;
        final int pid;
        final int callerUID;
        final long timeoutMs;
        final String status;
        final List<ProtocolRouteResult> routes;

        ProtocolDiagnosticResult(String nonce, String packageName, int pid, int callerUID,
                long timeoutMs, String status, List<ProtocolRouteResult> routes) {
            this.nonce = nonce;
            this.packageName = packageName;
            this.pid = pid;
            this.callerUID = callerUID;
            this.timeoutMs = timeoutMs;
            this.status = status;
            this.routes = routes;
        }

        String toJSON() {
            JSONObject object = new JSONObject();
            JSONArray routeArray = new JSONArray();
            try {
                for (ProtocolRouteResult route : routes) {
                    routeArray.put(route.toJSON());
                }
                object.put("nonce", nonce);
                object.put("package", packageName);
                object.put("pid", pid);
                object.put("caller_uid", callerUID);
                object.put("socket", ROOT_SOCKET_PATH);
                object.put("protocol_version", PROTOCOL_VERSION);
                object.put("timeout_ms", timeoutMs);
                object.put("status", status);
                object.put("routes", routeArray);
            } catch (JSONException impossible) {
                return "{\"status\":\"internal_error\"}";
            }
            return object.toString();
        }

        String summary() {
            StringBuilder summary = new StringBuilder();
            summary.append("manager routes: ").append(status).append('\n')
                    .append("caller UID=").append(callerUID)
                    .append(", timeout ms=").append(timeoutMs).append('\n');
            for (ProtocolRouteResult route : routes) {
                summary.append(route.route).append(": ").append(route.status)
                        .append(" (").append(route.elapsedMs).append("ms)\n");
            }
            return summary.toString().trim();
        }
    }
}
