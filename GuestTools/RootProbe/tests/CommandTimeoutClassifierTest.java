// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

/** Regression checks for exact daemon expiry versus local deadline text. */
public final class CommandTimeoutClassifierTest {
    private CommandTimeoutClassifierTest() {}

    public static void main(String[] args) {
        require(CommandTimeoutClassifier.isDaemonConsentExpiry(
                        "root access request timed out without a decision\n"),
                "daemon expiry response was not recognized");
        require(!CommandTimeoutClassifier.isDaemonConsentExpiry("command timed out"),
                "local deadline was mislabeled as daemon expiry");
        require(!CommandTimeoutClassifier.isDaemonConsentExpiry(""),
                "empty command output was mislabeled as daemon expiry");
        System.out.println("CommandTimeoutClassifierTest passed");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
