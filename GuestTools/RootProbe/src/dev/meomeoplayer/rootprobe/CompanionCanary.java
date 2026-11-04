// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

/**
 * JNI-backed marker owned by the private companion process. The controller
 * receives only the target address and marker digest through the private
 * Binder; the marker bytes never enter an Intent or a log record.
 */
final class CompanionCanary {
    private static final String LIBRARY_NAME = "meomeo_root_probe_canary";

    static {
        System.loadLibrary(LIBRARY_NAME);
    }

    private CompanionCanary() {}

    static native long initialize(byte[] marker);

    static native int length();

    static native boolean intact();

    static native void release();
}
