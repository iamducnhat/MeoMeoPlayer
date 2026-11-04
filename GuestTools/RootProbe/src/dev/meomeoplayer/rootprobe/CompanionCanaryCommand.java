// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import java.util.Arrays;

/**
 * The fixed command used by the same-UID cross-process QA diagnostic.
 *
 * The PID and address are returned by the private companion Binder. They are
 * never read from an Intent, shell argument, or host input, and the byte count
 * remains a compile-time constant.
 */
final class CompanionCanaryCommand {
    static final int CANARY_BYTES = 32;
    private static final byte UID_ZERO = '0';
    private static final byte LINE_FEED = '\n';

    private CompanionCanaryCommand() {}

    static String build(int targetPid, long targetAddress) {
        if (targetPid <= 0) {
            throw new IllegalArgumentException("companion-canary target PID must be positive");
        }
        if (targetAddress <= 0) {
            throw new IllegalArgumentException(
                    "companion-canary target address must be positive");
        }
        return "id -u; dd if=/proc/" + targetPid + "/mem bs=1 skip=" + targetAddress
                + " count=" + CANARY_BYTES + " 2>/dev/null";
    }

    static byte[] parse(byte[] output) {
        if (output == null || output.length != CANARY_BYTES + 2
                || output[0] != UID_ZERO || output[1] != LINE_FEED) {
            throw new IllegalArgumentException(
                    "companion-canary su output must be exactly 0\\n plus 32 bytes");
        }
        return Arrays.copyOfRange(output, 2, output.length);
    }
}
