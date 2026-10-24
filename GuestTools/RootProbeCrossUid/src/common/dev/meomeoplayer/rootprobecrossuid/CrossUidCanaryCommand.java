// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobecrossuid;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/**
 * The only command shape accepted by the cross-UID QA requester.
 *
 * Every interpolated value is produced by the authenticated Binder session or
 * by the requester's own process.  Token and decimal validation happens before
 * shell construction; there is no Intent-provided command, path, PID, address,
 * length, or target package.
 */
public final class CrossUidCanaryCommand {
    public static final int CANARY_BYTES = 32;
    private static final String HEADER_PREFIX = "MEOMEO_CROSS_UID_V1";

    private CrossUidCanaryCommand() {}

    public static String build(
            String runId,
            String sessionId,
            int requesterPid,
            int targetPid,
            long targetAddress) {
        requireToken(runId, "cross-UID run token");
        requireToken(sessionId, "cross-UID session token");
        if (requesterPid <= 0) throw new IllegalArgumentException("requester PID must be positive");
        if (targetPid <= 0) throw new IllegalArgumentException("target PID must be positive");
        if (targetAddress <= 0) {
            throw new IllegalArgumentException("target address must be positive");
        }
        // The shell values are decimal or lower-case hex only after the
        // checks above. The byte count and /proc path are compile-time fixed.
        return "printf '" + HEADER_PREFIX
                + " run=" + runId
                + " session=" + sessionId
                + " requester_pid=" + requesterPid
                + " target_pid=" + targetPid
                + "\\n'; id -u; dd if=/proc/" + targetPid
                + "/mem bs=1 skip=" + targetAddress
                + " count=" + CANARY_BYTES + " 2>/dev/null";
    }

    public static byte[] parse(
            byte[] output,
            String expectedRunId,
            String expectedSessionId,
            int expectedRequesterPid,
            int expectedTargetPid) {
        if (output == null) throw new IllegalArgumentException("missing su output");
        String expectedHeader = HEADER_PREFIX
                + " run=" + expectedRunId
                + " session=" + expectedSessionId
                + " requester_pid=" + expectedRequesterPid
                + " target_pid=" + expectedTargetPid
                + "\n";
        byte[] headerBytes = expectedHeader.getBytes(StandardCharsets.US_ASCII);
        int bodyStart = headerBytes.length;
        if (output.length != bodyStart + 2 + CANARY_BYTES
                || !startsWith(output, headerBytes)) {
            throw new IllegalArgumentException("cross-UID su output header or length mismatch");
        }
        if (output[bodyStart] != '0' || output[bodyStart + 1] != '\n') {
            throw new IllegalArgumentException("cross-UID su output did not report UID 0");
        }
        return Arrays.copyOfRange(output, bodyStart + 2, output.length);
    }

    private static boolean startsWith(byte[] value, byte[] prefix) {
        if (value.length < prefix.length) return false;
        for (int index = 0; index < prefix.length; index++) {
            if (value[index] != prefix[index]) return false;
        }
        return true;
    }

    private static void requireToken(String value, String label) {
        if (!CrossUidBinding.isToken(value)) {
            throw new IllegalArgumentException(label + " must be 32 lower-case hex characters");
        }
    }
}
