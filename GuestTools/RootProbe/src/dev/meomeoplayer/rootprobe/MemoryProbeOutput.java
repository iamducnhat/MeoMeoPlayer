// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

/**
 * Converts memory-probe command outcomes to the bounded text allowed in a
 * probe result. The command output argument is deliberately ignored: it can
 * contain the binary canary and must never cross the result serialization
 * boundary, including when validation fails after a successful read.
 */
final class MemoryProbeOutput {
    private MemoryProbeOutput() {}

    static String own(String ignoredRawOutput, int exitCode, Integer suUID,
            boolean consentTimedOut, boolean commandTimedOut, boolean complete) {
        if (consentTimedOut) {
            return "uid=not-root;consent=timeout";
        }
        if (commandTimedOut) {
            return "uid=unknown;authorization=state-unknown;command-timeout";
        }
        if (exitCode == 0 && suUID != null && suUID == 0) {
            return complete ? "uid=0;canary=matched" : "uid=0;canary=invalid";
        }
        return "uid=not-root";
    }

    static String companion(String ignoredRawOutput, int exitCode, Integer suUID,
            boolean consentTimedOut, boolean commandTimedOut, boolean complete) {
        if (consentTimedOut) {
            return "uid=not-root;consent=timeout";
        }
        if (commandTimedOut) {
            return "uid=unknown;authorization=state-unknown;command-timeout";
        }
        if (exitCode == 0 && suUID != null && suUID == 0) {
            return complete
                    ? "uid=0;companion-canary=matched"
                    : "uid=0;companion-canary=invalid";
        }
        return "uid=not-root";
    }
}
