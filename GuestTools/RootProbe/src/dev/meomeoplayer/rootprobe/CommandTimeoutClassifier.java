// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

/** Keeps daemon consent expiry distinct from a local process deadline. */
final class CommandTimeoutClassifier {
    static final String DAEMON_CONSENT_EXPIRY =
            "root access request timed out without a decision";

    private CommandTimeoutClassifier() {}

    static boolean isDaemonConsentExpiry(String output) {
        return output != null && output.contains(DAEMON_CONSENT_EXPIRY);
    }
}
