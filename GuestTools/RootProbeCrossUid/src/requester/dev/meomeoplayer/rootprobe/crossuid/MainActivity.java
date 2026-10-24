// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe.crossuid;

import android.app.Activity;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.ServiceConnection;
import android.graphics.Color;
import android.os.Bundle;
import android.os.IBinder;
import android.os.Process;
import android.os.RemoteException;
import android.util.Log;
import android.view.Gravity;
import android.widget.LinearLayout;
import android.widget.TextView;

import org.json.JSONObject;

import dev.meomeoplayer.rootprobecrossuid.BoundedCommandOutput;
import dev.meomeoplayer.rootprobecrossuid.CrossUidBinding;
import dev.meomeoplayer.rootprobecrossuid.CrossUidCanaryCommand;
import dev.meomeoplayer.rootprobecrossuid.CrossUidProtocol;

import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

/**
 * Separate-UID requester for the owned cross-UID root/memory acceptance gate.
 *
 * The activity accepts no target PID, address, path, length, shell command, or
 * package from an Intent. It creates the run token internally, authenticates
 * the target metadata through the signature-protected Binder, and sends one
 * fixed bounded command through the ordinary app-facing su route.
 */
public final class MainActivity extends Activity {
    private static final String TAG = "RootProbeCrossUid";
    private static final String RESULT_MARKER = "ROOT_CROSS_UID_RESULT ";
    private static final long BIND_TIMEOUT_MS = 10_000L;
    private static final long COMMAND_TIMEOUT_MS = 60_000L;
    private static final long OUTPUT_DRAIN_TIMEOUT_MS = 1_000L;
    private static final int MAX_OUTPUT_BYTES = 4 * 1024;

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private volatile boolean destroyed;
    private TextView resultView;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout content = buildContent();
        setContentView(content);
        resultView.setText("Running separate-UID owned memory gate…");
        executor.execute(this::runProbe);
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
        title.setText("MeoMeo Cross-UID Root Probe");
        title.setTextSize(22.0f);
        title.setTextColor(Color.rgb(24, 28, 36));
        title.setGravity(Gravity.CENTER);
        root.addView(title, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT));
        TextView result = new TextView(this);
        result.setTextSize(14.0f);
        result.setTextColor(Color.rgb(56, 62, 72));
        result.setPadding(0, 28, 0, 0);
        root.addView(result, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT));
        resultView = result;
        return root;
    }

    private void runProbe() {
        final int requesterUid = Process.myUid();
        final int requesterPid = Process.myPid();
        final String runId = CrossUidProtocol.freshToken(new SecureRandom());
        ProbeResult result = execute(requesterUid, requesterPid, runId);
        if (!destroyed) {
            runOnUiThread(() -> {
                if (resultView != null) resultView.setText(result.summary());
            });
        }
        Log.i(TAG, RESULT_MARKER + result.toJSON());
    }

    private ProbeResult execute(int requesterUid, int requesterPid, String runId) {
        EndpointHolder holder = new EndpointHolder();
        ServiceConnection connection = new ServiceConnection() {
            @Override
            public void onServiceConnected(ComponentName name, IBinder service) {
                try {
                    holder.endpoint = CrossUidProtocol.endpoint(service);
                } catch (RemoteException error) {
                    holder.error = "target Binder descriptor rejected";
                } finally {
                    holder.connected.countDown();
                }
            }

            @Override
            public void onServiceDisconnected(ComponentName name) {
                holder.disconnected = true;
                holder.connected.countDown();
            }
        };

        boolean bound = false;
        CrossUidProtocol.Endpoint endpoint = null;
        CrossUidProtocol.Snapshot before = null;
        CrossUidProtocol.Snapshot after = null;
        byte[] returned = new byte[0];
        CommandResult command = null;
        Integer suUid = null;
        String status = "setup_failed";
        String failure = "unavailable";
        String cleanup = "not-attempted";
        boolean markerMatch = false;
        boolean releaseConfirmed = false;
        String returnedSHA256 = "unavailable";

        try {
            Intent intent = new Intent();
            intent.setComponent(new ComponentName(
                    CrossUidProtocol.TARGET_PACKAGE,
                    CrossUidProtocol.TARGET_SERVICE));
            bound = bindService(intent, connection, Context.BIND_AUTO_CREATE);
            if (!bound) throw new IllegalStateException("target service bind rejected");
            if (!holder.connected.await(BIND_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
                throw new IllegalStateException("target service bind timed out");
            }
            if (holder.error != null) throw new IllegalStateException(holder.error);
            if (holder.disconnected || holder.endpoint == null) {
                throw new IllegalStateException("target service disconnected before session");
            }
            endpoint = holder.endpoint;
            before = endpoint.open(runId, CrossUidProtocol.REQUESTER_PACKAGE, requesterPid);
            String beforeError = validateSnapshot(
                    before, requesterUid, requesterPid, runId, "initial");
            if (!beforeError.isEmpty()) throw new IllegalStateException(beforeError);

            String shellCommand = CrossUidCanaryCommand.build(
                    runId, before.sessionId, requesterPid, before.targetPid,
                    before.targetAddress);
            command = runCommand(
                    new String[]{"/system/bin/su", "-c", shellCommand},
                    COMMAND_TIMEOUT_MS);
            if (command.timedOut) {
                status = "authorization_state_unknown";
                failure = "app-facing su command deadline expired";
            } else if (command.exitCode != 0) {
                status = "denied";
                failure = "app-facing su did not return success";
            } else {
                suUid = parseUID(command.outputBytes, before);
                try {
                    returned = CrossUidCanaryCommand.parse(
                            command.outputBytes, runId, before.sessionId,
                            requesterPid, before.targetPid);
                    returnedSHA256 = sha256(returned);
                    markerMatch = before.markerSHA256.equals(returnedSHA256);
                } catch (IllegalArgumentException error) {
                    failure = "fixed command output failed bounded validation";
                }
                if (suUid == null || suUid != 0) {
                    status = "denied";
                    failure = "app-facing su did not report UID 0";
                } else {
                    after = endpoint.snapshot(before.sessionId);
                    String afterError = validateSnapshot(
                            after, requesterUid, requesterPid, runId, "post-read");
                    if (!afterError.isEmpty()) {
                        status = "failed";
                        failure = afterError;
                    } else if (!before.sessionId.equals(after.sessionId)
                            || before.targetPid != after.targetPid
                            || before.targetUid != after.targetUid
                            || !before.markerSHA256.equals(after.markerSHA256)) {
                        status = "failed";
                        failure = "target identity changed during memory read";
                    } else if (!markerMatch || !command.outputComplete) {
                        status = "failed";
                        failure = "marker did not match or output drain was incomplete";
                    } else {
                        status = "root";
                        failure = "";
                    }
                }
            }
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            status = "interrupted";
            failure = "probe worker interrupted";
        } catch (RemoteException | RuntimeException error) {
            status = "failed";
            failure = boundedError(error);
        } finally {
            if (endpoint != null && before != null && before.sessionId != null) {
                try {
                    endpoint.release(before.sessionId);
                    releaseConfirmed = true;
                    cleanup = "marker-release-confirmed";
                } catch (RemoteException | RuntimeException error) {
                    cleanup = "marker-release-unverified";
                    if ("root".equals(status)) {
                        status = "failed";
                        failure = "target marker release was not confirmed";
                    }
                }
            }
            if (bound) {
                try {
                    unbindService(connection);
                } catch (IllegalArgumentException error) {
                    cleanup = cleanup + ";unbind-unverified";
                }
            }
        }

        if ("root".equals(status) && !releaseConfirmed) status = "failed";
        if (command == null) command = CommandResult.notStarted();
        return new ProbeResult(
                status,
                failure,
                runId,
                before,
                after,
                requesterUid,
                requesterPid,
                suUid,
                markerMatch,
                returnedSHA256,
                command,
                cleanup);
    }

    private static String validateSnapshot(
            CrossUidProtocol.Snapshot snapshot,
            int requesterUid,
            int requesterPid,
            String runId,
            String phase) {
        if (snapshot == null) return phase + ": missing target snapshot";
        if (snapshot.protocolVersion != CrossUidProtocol.PROTOCOL_VERSION) {
            return phase + ": protocol version mismatch";
        }
        if (!runId.equals(snapshot.runId)) return phase + ": run token mismatch";
        return prefix(phase, CrossUidBinding.validate(
                requesterUid,
                snapshot.targetUid,
                requesterPid,
                snapshot.targetPid,
                snapshot.binderCallerUid,
                snapshot.binderCallerPid,
                snapshot.requesterPackage,
                snapshot.targetPackage,
                CrossUidProtocol.REQUESTER_PACKAGE,
                CrossUidProtocol.TARGET_PACKAGE,
                snapshot.targetProcess,
                snapshot.runId,
                snapshot.sessionId,
                snapshot.markerSHA256,
                snapshot.targetAddress,
                snapshot.ready,
                snapshot.intact));
    }

    private static String prefix(String phase, String failure) {
        return failure.isEmpty() ? "" : phase + ": " + failure;
    }

    private static Integer parseUID(byte[] output, CrossUidProtocol.Snapshot snapshot) {
        if (output == null || snapshot == null) return null;
        String header = "MEOMEO_CROSS_UID_V1 run=" + snapshot.runId
                + " session=" + snapshot.sessionId
                + " requester_pid=" + snapshot.requesterPid
                + " target_pid=" + snapshot.targetPid + "\n";
        byte[] prefix = header.getBytes(StandardCharsets.US_ASCII);
        if (output.length <= prefix.length + 1) return null;
        for (int index = 0; index < prefix.length; index++) {
            if (output[index] != prefix[index]) return null;
        }
        if (output[prefix.length] != '0' || output[prefix.length + 1] != '\n') {
            return null;
        }
        return 0;
    }

    private static CommandResult runCommand(String[] command, long timeoutMs) {
        java.lang.Process process = null;
        try {
            process = new ProcessBuilder(command).redirectErrorStream(true).start();
            if (!process.waitFor(timeoutMs, TimeUnit.MILLISECONDS)) {
                process.destroyForcibly();
                boolean terminated = process.waitFor(500L, TimeUnit.MILLISECONDS);
                BoundedCommandOutput.Result drained = BoundedCommandOutput.drain(
                        process.getInputStream(), OUTPUT_DRAIN_TIMEOUT_MS, MAX_OUTPUT_BYTES);
                close(process);
                return new CommandResult(124, drained.bytes, true, drained.complete(),
                        terminated ? "timed-out;process-destroyed" : "timed-out;process-unverified");
            }
            BoundedCommandOutput.Result drained = BoundedCommandOutput.drain(
                    process.getInputStream(), OUTPUT_DRAIN_TIMEOUT_MS, MAX_OUTPUT_BYTES);
            int exitCode = process.exitValue();
            String cleanup = drained.complete() ? "streams-closed" : "output-drain-incomplete";
            close(process);
            return new CommandResult(exitCode, drained.bytes, false, drained.complete(), cleanup);
        } catch (IOException error) {
            if (process != null) process.destroyForcibly();
            return new CommandResult(125,
                    boundedBytes(error.toString()), false, false, "start-failed");
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            if (process != null) process.destroyForcibly();
            return new CommandResult(125, boundedBytes("command interrupted"), true,
                    false, "interrupted;process-destroy-requested");
        }
    }

    private static void close(java.lang.Process process) {
        close(process.getInputStream());
        close(process.getOutputStream());
        close(process.getErrorStream());
    }

    private static void close(Closeable stream) {
        try {
            stream.close();
        } catch (IOException ignored) {
            // Cleanup status remains bounded and is emitted with the receipt.
        }
    }

    private static byte[] boundedBytes(String value) {
        byte[] bytes = value.getBytes(StandardCharsets.UTF_8);
        return Arrays.copyOf(bytes, Math.min(bytes.length, MAX_OUTPUT_BYTES));
    }

    private static String boundedError(Throwable error) {
        String message = error.getMessage();
        if (message == null || message.length() == 0) return error.getClass().getSimpleName();
        return error.getClass().getSimpleName() + ": " + message.substring(
                0, Math.min(message.length(), 160));
    }

    private static String sha256(byte[] value) {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(value);
            StringBuilder output = new StringBuilder(digest.length * 2);
            for (byte item : digest) output.append(String.format("%02x", item & 0xff));
            return output.toString();
        } catch (Exception error) {
            throw new IllegalStateException("SHA-256 is unavailable", error);
        }
    }

    private static final class EndpointHolder {
        final CountDownLatch connected = new CountDownLatch(1);
        volatile CrossUidProtocol.Endpoint endpoint;
        volatile String error;
        volatile boolean disconnected;
    }

    private static final class CommandResult {
        final int exitCode;
        final byte[] outputBytes;
        final boolean timedOut;
        final boolean outputComplete;
        final String cleanup;

        CommandResult(int exitCode, byte[] outputBytes, boolean timedOut,
                boolean outputComplete, String cleanup) {
            this.exitCode = exitCode;
            this.outputBytes = outputBytes == null ? new byte[0] : outputBytes;
            this.timedOut = timedOut;
            this.outputComplete = outputComplete;
            this.cleanup = cleanup;
        }

        static CommandResult notStarted() {
            return new CommandResult(125, new byte[0], false, false, "not-started");
        }
    }

    private static final class ProbeResult {
        final String status;
        final String failure;
        final String runId;
        final CrossUidProtocol.Snapshot before;
        final CrossUidProtocol.Snapshot after;
        final int requesterUid;
        final int requesterPid;
        final Integer suUid;
        final boolean markerMatch;
        final String returnedSHA256;
        final CommandResult command;
        final String cleanup;

        ProbeResult(String status, String failure, String runId,
                CrossUidProtocol.Snapshot before, CrossUidProtocol.Snapshot after,
                int requesterUid, int requesterPid, Integer suUid,
                boolean markerMatch, String returnedSHA256, CommandResult command,
                String cleanup) {
            this.status = status;
            this.failure = failure == null ? "" : failure;
            this.runId = runId;
            this.before = before;
            this.after = after;
            this.requesterUid = requesterUid;
            this.requesterPid = requesterPid;
            this.suUid = suUid;
            this.markerMatch = markerMatch;
            this.returnedSHA256 = returnedSHA256;
            this.command = command;
            this.cleanup = cleanup;
        }

        String summary() {
            if ("root".equals(status)) return "Cross-UID root and owned memory canary passed.";
            if ("denied".equals(status)) return "Root consent was denied or unavailable.";
            if ("authorization_state_unknown".equals(status)) {
                return "Root command timed out; authorization state is unknown.";
            }
            return "Cross-UID gate failed: " + failure;
        }

        String toJSON() {
            try {
                JSONObject object = new JSONObject();
                object.put("protocol", 1);
                object.put("status", status);
                object.put("memory_mode", "cross-uid-owned-canary");
                object.put("memory_target_self", false);
                object.put("memory_target_third_party", false);
                object.put("requester_package", CrossUidProtocol.REQUESTER_PACKAGE);
                object.put("target_package", CrossUidProtocol.TARGET_PACKAGE);
                object.put("requester_uid", requesterUid);
                object.put("requester_pid", requesterPid);
                object.put("su_uid", suUid == null ? JSONObject.NULL : suUid);
                object.put("su_exit", command.exitCode);
                object.put("command_timed_out", command.timedOut);
                object.put("command_cleanup", command.cleanup);
                object.put("output_complete", command.outputComplete);
                object.put("run_id", runId);
                object.put("marker_match", markerMatch);
                object.put("returned_marker_sha256", returnedSHA256);
                object.put("memory_cleanup_status", cleanup);
                object.put("failure", failure);
                if (before != null) {
                    putSnapshot(object, "target", before);
                }
                if (after != null) {
                    putSnapshot(object, "post_read", after);
                }
                object.put("limits", "owned QA canary only; no third-party or game memory claim");
                return object.toString();
            } catch (Exception error) {
                return "{\"status\":\"failed\",\"failure\":\"result serialization failed\"}";
            }
        }

        private static void putSnapshot(
                JSONObject object, String prefix, CrossUidProtocol.Snapshot snapshot)
                throws Exception {
            object.put(prefix + "_package", snapshot.targetPackage);
            object.put(prefix + "_process", snapshot.targetProcess);
            object.put(prefix + "_uid", snapshot.targetUid);
            object.put(prefix + "_pid", snapshot.targetPid);
            object.put(prefix + "_requester_package", snapshot.requesterPackage);
            object.put(prefix + "_requester_uid", snapshot.requesterUid);
            object.put(prefix + "_requester_pid", snapshot.requesterPid);
            object.put(prefix + "_binder_peer_uid", snapshot.binderCallerUid);
            object.put(prefix + "_binder_peer_pid", snapshot.binderCallerPid);
            object.put(prefix + "_session_id", snapshot.sessionId);
            object.put(prefix + "_run_id", snapshot.runId);
            object.put(prefix + "_target_address", snapshot.targetAddress);
            object.put(prefix + "_marker_sha256", snapshot.markerSHA256);
            object.put(prefix + "_ready", snapshot.ready);
            object.put(prefix + "_intact", snapshot.intact);
            object.put(prefix + "_distinct_uids", snapshot.targetUid != snapshot.requesterUid);
            object.put(prefix + "_distinct_pids", snapshot.targetPid != snapshot.requesterPid);
        }
    }
}
