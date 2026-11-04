// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobecrossuid;

/** Host-JVM checks for the distinct-UID/PID and session binding gate. */
public final class CrossUidBindingTest {
    private CrossUidBindingTest() {}

    public static void main(String[] args) {
        String valid = CrossUidBinding.validate(
                10234, 10235, 4321, 8765, 10234, 4321,
                "dev.meomeoplayer.rootprobe.crossuid",
                "dev.meomeoplayer.rootprobecanary",
                "dev.meomeoplayer.rootprobe.crossuid",
                "dev.meomeoplayer.rootprobecanary",
                "dev.meomeoplayer.rootprobecanary:crossuid_target",
                "0123456789abcdef0123456789abcdef",
                "fedcba9876543210fedcba9876543210",
                "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                0x7000000000L, true, true);
        require(valid.isEmpty(), "valid separate-UID binding rejected: " + valid);
        require(CrossUidBinding.validate(
                10234, 10234, 4321, 8765, 10234, 4321,
                "dev.meomeoplayer.rootprobe.crossuid", "dev.meomeoplayer.rootprobecanary",
                "dev.meomeoplayer.rootprobe.crossuid", "dev.meomeoplayer.rootprobecanary",
                "dev.meomeoplayer.rootprobecanary:crossuid_target",
                "0123456789abcdef0123456789abcdef",
                "fedcba9876543210fedcba9876543210",
                "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                1, true, true).equals("uids-not-distinct"),
                "same UID was accepted");
        require(CrossUidBinding.validate(
                10234, 10235, 4321, 8765, 10234, 9999,
                "dev.meomeoplayer.rootprobe.crossuid", "dev.meomeoplayer.rootprobecanary",
                "dev.meomeoplayer.rootprobe.crossuid", "dev.meomeoplayer.rootprobecanary",
                "dev.meomeoplayer.rootprobecanary:crossuid_target",
                "0123456789abcdef0123456789abcdef",
                "fedcba9876543210fedcba9876543210",
                "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                1, true, true).equals("binder-caller-pid-mismatch"),
                "unbound Binder PID was accepted");
        System.out.println("CrossUidBindingTest passed");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
