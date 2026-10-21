// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import java.util.Arrays;

/**
 * The only command shape the own-canary diagnostic may send through su.
 *
 * This class deliberately accepts no shell fragment, path, address text, or
 * length from an Intent. The activity supplies only its own PID and the
 * address returned by its JNI canary allocator; this helper validates both and
 * uses a fixed 32-byte read.
 */
final class OwnCanaryCommand {
    static final int CANARY_BYTES = 32;
    private static final byte UID_ZERO = '0';
    private static final byte LINE_FEED = '\n';

    private OwnCanaryCommand() {}

    static String build(int pid, long address) {
        if (pid <= 0) {
            throw new IllegalArgumentException("own-canary PID must be positive");
        }
        if (address <= 0) {
            throw new IllegalArgumentException("own-canary address must be positive");
        }
        // Every interpolated value is produced internally and is decimal-only
        // after the validation above. There is no Intent-provided command or
        // path and the byte count is a compile-time constant.
        return "id -u; dd if=/proc/" + pid + "/mem bs=1 skip=" + address
                + " count=" + CANARY_BYTES + " 2>/dev/null";
    }

    static byte[] parse(byte[] output) {
        if (output == null || output.length != CANARY_BYTES + 2
                || output[0] != UID_ZERO || output[1] != LINE_FEED) {
            throw new IllegalArgumentException(
                    "own-canary su output must be exactly 0\\n plus 32 bytes");
        }
        return Arrays.copyOfRange(output, 2, output.length);
    }
}
