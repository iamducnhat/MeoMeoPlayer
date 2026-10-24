// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobecrossuid;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/** Host-JVM checks for the fixed, session-bound command boundary. */
public final class CrossUidCanaryCommandTest {
    private CrossUidCanaryCommandTest() {}

    public static void main(String[] args) {
        String run = "0123456789abcdef0123456789abcdef";
        String session = "fedcba9876543210fedcba9876543210";
        String command = CrossUidCanaryCommand.build(run, session, 4321, 8765, 0x7000000000L);
        require(command.equals(
                "printf 'MEOMEO_CROSS_UID_V1 run=0123456789abcdef0123456789abcdef "
                + "session=fedcba9876543210fedcba9876543210 requester_pid=4321 "
                + "target_pid=8765\\n'; id -u; dd if=/proc/8765/mem bs=1 "
                + "skip=481036337152 count=32 2>/dev/null"),
                "cross-UID command shape changed");
        require(command.indexOf("$") < 0 && command.indexOf("`") < 0
                        && command.indexOf("input") < 0,
                "cross-UID command contains shell input");

        byte[] expected = new byte[CrossUidCanaryCommand.CANARY_BYTES];
        for (int index = 0; index < expected.length; index++) expected[index] = (byte) (index + 7);
        String header = "MEOMEO_CROSS_UID_V1 run=" + run + " session=" + session
                + " requester_pid=4321 target_pid=8765\n";
        byte[] output = new byte[header.getBytes(StandardCharsets.US_ASCII).length + 2
                + expected.length];
        byte[] headerBytes = header.getBytes(StandardCharsets.US_ASCII);
        System.arraycopy(headerBytes, 0, output, 0, headerBytes.length);
        output[headerBytes.length] = '0';
        output[headerBytes.length + 1] = '\n';
        System.arraycopy(expected, 0, output, headerBytes.length + 2, expected.length);
        require(Arrays.equals(expected, CrossUidCanaryCommand.parse(output, run, session, 4321, 8765)),
                "valid cross-UID output was not parsed");

        expectIllegalArgument(() -> CrossUidCanaryCommand.build("bad", session, 1, 2, 3));
        expectIllegalArgument(() -> CrossUidCanaryCommand.build(run, session, 0, 2, 3));
        expectIllegalArgument(() -> CrossUidCanaryCommand.parse(output, run, session, 4321, 9999));
        output[headerBytes.length] = '1';
        expectIllegalArgument(() -> CrossUidCanaryCommand.parse(output, run, session, 4321, 8765));
        System.out.println("CrossUidCanaryCommandTest passed");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }

    private static void expectIllegalArgument(Runnable action) {
        try {
            action.run();
        } catch (IllegalArgumentException expected) {
            return;
        }
        throw new AssertionError("expected IllegalArgumentException");
    }
}
