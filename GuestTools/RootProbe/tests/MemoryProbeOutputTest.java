// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

/** Regression checks for the memory-result serialization boundary. */
public final class MemoryProbeOutputTest {
    private MemoryProbeOutputTest() {}

    public static void main(String[] args) {
        String rawCanary = "0\npost-read-canary-bytes-must-never-escape";
        // Model a successful UID-0 read followed by a target snapshot or
        // native-intact exception. The result must remain the bounded invalid
        // summary and must not fall back to the raw command output.
        String postReadFailure = MemoryProbeOutput.own(
                rawCanary, 0, 0, false, false, false);
        require("uid=0;canary=invalid".equals(postReadFailure),
                "post-read failure was not serialized as invalid");
        require(!postReadFailure.contains("post-read-canary-bytes"),
                "post-read raw canary escaped into own result");

        String companionFailure = MemoryProbeOutput.companion(
                rawCanary, 0, 0, false, false, false);
        require("uid=0;companion-canary=invalid".equals(companionFailure),
                "companion post-read failure was not serialized as invalid");
        require(!companionFailure.contains("post-read-canary-bytes"),
                "post-read raw canary escaped into companion result");

        require("uid=not-root;consent=timeout".equals(
                        MemoryProbeOutput.companion(rawCanary, 125, null, true, false, false)),
                "daemon consent timeout was not reduced to bounded summary");
        require("uid=unknown;authorization=state-unknown;command-timeout".equals(
                        MemoryProbeOutput.companion(rawCanary, 124, null, false, true, false)),
                "local command timeout was mislabeled as consent timeout");
        System.out.println("MemoryProbeOutputTest passed");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
