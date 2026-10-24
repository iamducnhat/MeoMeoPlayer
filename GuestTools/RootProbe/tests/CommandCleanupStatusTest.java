// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

/** Verifies incomplete output cleanup never implies descendant cleanup. */
public final class CommandCleanupStatusTest {
    private CommandCleanupStatusTest() {}

    public static void main(String[] args) {
        BoundedCommandOutput.Result drainTimeout = new BoundedCommandOutput.Result(
                new byte[0], false, false, true, false);
        require(CommandCleanupStatus.withOutputDrain("streams-closed", drainTimeout)
                        .equals("streams-closed;output-drain-timeout;descendants-unverified"),
                "drain timeout omitted descendant uncertainty");

        BoundedCommandOutput.Result drainFailure = new BoundedCommandOutput.Result(
                new byte[0], false, false, false, false);
        require(CommandCleanupStatus.withOutputDrain("streams-closed", drainFailure)
                        .equals("streams-closed;output-drain-failed;descendants-unverified"),
                "drain failure omitted descendant uncertainty");
        System.out.println("CommandCleanupStatusTest passed");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
