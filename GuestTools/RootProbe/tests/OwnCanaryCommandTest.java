// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/** Small host-JVM test for the fixed command/parser safety boundary. */
public final class OwnCanaryCommandTest {
    private OwnCanaryCommandTest() {}

    public static void main(String[] args) {
        String command = OwnCanaryCommand.build(1234, 0x7000000000L);
        require(command.equals(
                "id -u; dd if=/proc/1234/mem bs=1 skip=481036337152 count=32 2>/dev/null"),
                "command shape changed");
        require(command.indexOf("$" ) < 0 && command.indexOf("`") < 0
                && command.indexOf("input") < 0, "command contains shell input");

        byte[] expected = new byte[OwnCanaryCommand.CANARY_BYTES];
        for (int index = 0; index < expected.length; index++) {
            expected[index] = (byte) (index * 3 + 7);
        }
        byte[] output = new byte[expected.length + 2];
        output[0] = '0';
        output[1] = '\n';
        System.arraycopy(expected, 0, output, 2, expected.length);
        require(Arrays.equals(expected, OwnCanaryCommand.parse(output)),
                "valid su output was not parsed");

        expectIllegalArgument(() -> OwnCanaryCommand.build(0, 1));
        expectIllegalArgument(() -> OwnCanaryCommand.build(1, 0));
        expectIllegalArgument(() -> OwnCanaryCommand.parse(
                "0\nshort".getBytes(StandardCharsets.US_ASCII)));
        output[0] = '1';
        expectIllegalArgument(() -> OwnCanaryCommand.parse(output));
        System.out.println("OwnCanaryCommandTest passed");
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
