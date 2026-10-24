// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobecanary;

/** JNI-backed private page owned by the target APK's process. */
final class TargetCanary {
    private static final String LIBRARY_NAME = "meomeo_cross_uid_canary";

    static {
        System.loadLibrary(LIBRARY_NAME);
    }

    private TargetCanary() {}

    static native long initialize(byte[] marker);

    static native int length();

    static native boolean intact();

    static native void release();
}
