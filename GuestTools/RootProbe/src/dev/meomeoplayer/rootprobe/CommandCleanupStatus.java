// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

/** Adds bounded output-drain evidence without claiming descendant cleanup. */
final class CommandCleanupStatus {
    private CommandCleanupStatus() {}

    static String withOutputDrain(String processStatus, BoundedCommandOutput.Result result) {
        if (result.timedOut) {
            return processStatus + ";output-drain-timeout;descendants-unverified";
        }
        if (result.truncated) {
            return processStatus + ";output-truncated;descendants-unverified";
        }
        if (!result.complete()) {
            return processStatus + ";output-drain-failed;descendants-unverified";
        }
        return processStatus + ";output-drained";
    }
}
