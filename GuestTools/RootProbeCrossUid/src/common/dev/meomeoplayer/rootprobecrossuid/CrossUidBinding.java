// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobecrossuid;

/**
 * Pure validation for the owned cross-UID canary boundary.
 *
 * The values are supplied by the authenticated target Binder and by the
 * requester's own process.  This class deliberately has no Android or shell
 * dependency so the binding rules can be exercised on the host.
 */
public final class CrossUidBinding {
    private CrossUidBinding() {}

    public static String validate(
            int requesterUid,
            int targetUid,
            int requesterPid,
            int targetPid,
            int binderCallerUid,
            int binderCallerPid,
            String requesterPackage,
            String targetPackage,
            String expectedRequesterPackage,
            String expectedTargetPackage,
            String targetProcess,
            String runId,
            String sessionId,
            String markerSHA256,
            long address,
            boolean ready,
            boolean intact) {
        if (requesterUid <= 0 || targetUid <= 0) return "uid-invalid";
        if (requesterUid == targetUid) return "uids-not-distinct";
        if (requesterPid <= 0 || targetPid <= 0) return "pid-invalid";
        if (requesterPid == targetPid) return "pids-not-distinct";
        if (binderCallerUid != requesterUid) return "binder-caller-uid-mismatch";
        if (binderCallerPid != requesterPid) return "binder-caller-pid-mismatch";
        if (!same(requesterPackage, expectedRequesterPackage)) {
            return "requester-package-mismatch";
        }
        if (!same(targetPackage, expectedTargetPackage)) return "target-package-mismatch";
        if (targetProcess == null || targetProcess.length() == 0
                || !targetProcess.startsWith(expectedTargetPackage + ":")) {
            return "target-process-mismatch";
        }
        if (!isToken(runId) || !isToken(sessionId)) return "session-token-invalid";
        if (!isSHA256(markerSHA256)) return "marker-digest-invalid";
        if (address <= 0) return "target-address-invalid";
        if (!ready || !intact) return "target-canary-not-ready";
        return "";
    }

    public static boolean isToken(String value) {
        if (value == null || value.length() != 32) return false;
        for (int index = 0; index < value.length(); index++) {
            char valueAt = value.charAt(index);
            boolean decimal = valueAt >= '0' && valueAt <= '9';
            boolean lowerHex = valueAt >= 'a' && valueAt <= 'f';
            if (!decimal && !lowerHex) return false;
        }
        return true;
    }

    public static boolean isSHA256(String value) {
        if (value == null || value.length() != 64) return false;
        for (int index = 0; index < value.length(); index++) {
            char valueAt = value.charAt(index);
            boolean decimal = valueAt >= '0' && valueAt <= '9';
            boolean lowerHex = valueAt >= 'a' && valueAt <= 'f';
            if (!decimal && !lowerHex) return false;
        }
        return true;
    }

    private static boolean same(String left, String right) {
        return left != null && left.equals(right);
    }
}
