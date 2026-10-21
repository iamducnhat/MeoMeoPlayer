// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

/**
 * JNI-backed, process-owned memory canary used only by the opt-in root
 * acceptance probe. The class is not loaded by the normal or manager-routes
 * probe, so those paths do not depend on the native library.
 */
final class OwnCanary {
    private static final String LIBRARY_NAME = "meomeo_root_probe_canary";

    static {
        System.loadLibrary(LIBRARY_NAME);
    }

    private OwnCanary() {}

    static native long initialize();

    static native byte[] marker();

    static native int length();

    static native boolean intact();
}
