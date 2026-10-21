// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.root;

import android.content.Context;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.concurrent.TimeUnit;

/**
 * Small manager-side adapter for the daemon's authenticated consent queue.
 *
 * The activity and the background service intentionally re-query the daemon
 * instead of trusting an Intent extra. The UID and request ID displayed in the
 * dialog therefore come from the same root-owned pending record that is used
 * to unblock the waiting su client.
 */
final class RootConsentProtocol {
    private static final String SU = "/system/bin/su";
    private static final long POLL_COMMAND_TIMEOUT_MS = 2_500L;
    // meomeorootd bounds --consent-wait at 45 seconds. Leave enough room for
    // the response frame and process teardown, while still bounding a broken
    // daemon or socket forever.
    private static final long WAIT_COMMAND_TIMEOUT_MS = 50_000L;
    private static final int MAX_OUTPUT = 8 * 1024;

    private RootConsentProtocol() {}

    static Pending poll(Context context) {
        CommandResult result = run(POLL_COMMAND_TIMEOUT_MS, SU, "--consent-poll");
        if (result.exitCode != 0) return null;
        ParseResult parsed = parsePending(result.output);
        return parsed.valid ? parsed.pending : null;
    }

    static WaitResult waitForPending(Context context) {
        return waitForPending(context, 0L);
    }

    static WaitResult waitForPending(Context context, long knownRequestId) {
        String[] command = knownRequestId == 0L
                ? new String[] {SU, "--consent-wait"}
                : new String[] {SU, "--consent-wait", Long.toUnsignedString(knownRequestId)};
        CommandResult result = run(WAIT_COMMAND_TIMEOUT_MS, command);
        ParseResult parsed = parsePending(result.output);
        return new WaitResult(result.exitCode == 0 && parsed.valid, parsed.pending);
    }

    private static ParseResult parsePending(String output) {
        String line = output.trim();
        if (line.equals("NONE")) return new ParseResult(true, null);
        String[] fields = line.split("\\s+");
        if (fields.length != 4 || !"PENDING".equals(fields[0])) {
            return new ParseResult(false, null);
        }
        try {
            long requestId = Long.parseUnsignedLong(fields[1]);
            int uid = Integer.parseInt(fields[2]);
            int pid = Integer.parseInt(fields[3]);
            if (requestId == 0L || uid < 0 || pid <= 0) {
                return new ParseResult(false, null);
            }
            return new ParseResult(true, new Pending(requestId, uid, pid));
        } catch (NumberFormatException error) {
            return new ParseResult(false, null);
        }
    }

    static boolean decide(Context context, long requestId, String action) {
        String unsignedRequestId = Long.toUnsignedString(requestId);
        return run(POLL_COMMAND_TIMEOUT_MS, SU, "--root-consent", unsignedRequestId, action)
                .exitCode == 0;
    }

    private static CommandResult run(long timeoutMs, String... command) {
        java.lang.Process process = null;
        try {
            process = new ProcessBuilder(command).redirectErrorStream(true).start();
            if (!process.waitFor(timeoutMs, TimeUnit.MILLISECONDS)) {
                process.destroyForcibly();
                return new CommandResult(124, "command timed out");
            }
            return new CommandResult(process.exitValue(), readLimited(process.getInputStream()));
        } catch (IOException error) {
            if (process != null) process.destroyForcibly();
            return new CommandResult(125, error.toString());
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            if (process != null) process.destroyForcibly();
            return new CommandResult(125, "interrupted");
        }
    }

    private static String readLimited(InputStream stream) throws IOException {
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        byte[] buffer = new byte[512];
        int count;
        while ((count = stream.read(buffer)) != -1) {
            int remaining = MAX_OUTPUT - output.size();
            if (remaining > 0) output.write(buffer, 0, Math.min(count, remaining));
            if (output.size() >= MAX_OUTPUT) break;
        }
        return output.toString("UTF-8");
    }

    static final class Pending {
        final long requestId;
        final int uid;
        final int pid;

        Pending(long requestId, int uid, int pid) {
            this.requestId = requestId;
            this.uid = uid;
            this.pid = pid;
        }
    }

    static final class WaitResult {
        final boolean successful;
        final Pending pending;

        WaitResult(boolean successful, Pending pending) {
            this.successful = successful;
            this.pending = pending;
        }
    }

    private static final class ParseResult {
        final boolean valid;
        final Pending pending;

        ParseResult(boolean valid, Pending pending) {
            this.valid = valid;
            this.pending = pending;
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
