package dev.meomeoplayer.home;

/**
 * Build-time switch for the Home redraw diagnostic instrumentation.
 *
 * This file is replaced in the temporary build directory by
 * {@code Scripts/build-home.sh}.  The checked-in source is deliberately
 * disabled so a normal Home APK has no diagnostic surface or logging path.
 */
final class HomeQaBuildConfig {
    static final boolean ENABLED = false;

    private HomeQaBuildConfig() {
    }
}
