// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/** Host-JVM checks for the fixed same-UID cross-process command boundary. */
public final class CompanionCanaryCommandTest {
    private CompanionCanaryCommandTest() {}

    public static void main(String[] args) {
        String command = CompanionCanaryCommand.build(4321, 0x7000000000L);
        require(command.equals(
                "id -u; dd if=/proc/4321/mem bs=1 skip=481036337152 count=32 2>/dev/null"),
                "companion command shape changed");
        require(command.indexOf("$") < 0 && command.indexOf("`") < 0
                        && command.indexOf("input") < 0,
                "companion command contains shell input");

        byte[] expected = new byte[CompanionCanaryCommand.CANARY_BYTES];
        for (int index = 0; index < expected.length; index++) {
            expected[index] = (byte) (index * 11 + 3);
        }
        byte[] output = new byte[expected.length + 2];
        output[0] = '0';
        output[1] = '\n';
        System.arraycopy(expected, 0, output, 2, expected.length);
        require(Arrays.equals(expected, CompanionCanaryCommand.parse(output)),
                "valid companion su output was not parsed");

        expectIllegalArgument(() -> CompanionCanaryCommand.build(0, 1));
        expectIllegalArgument(() -> CompanionCanaryCommand.build(1, 0));
        expectIllegalArgument(() -> CompanionCanaryCommand.parse(
                "0\nshort".getBytes(StandardCharsets.US_ASCII)));
        output[0] = '1';
        expectIllegalArgument(() -> CompanionCanaryCommand.parse(output));
        System.out.println("CompanionCanaryCommandTest passed");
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
