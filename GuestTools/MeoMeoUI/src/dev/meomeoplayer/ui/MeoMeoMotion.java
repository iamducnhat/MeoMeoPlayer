package dev.meomeoplayer.ui;

import android.content.ContentResolver;
import android.provider.Settings;

/** Motion policy shared by guest surfaces; no custom animation engine. */
public final class MeoMeoMotion {
    public static final long STATE_CHANGE_MS = 180L;
    public static final long EMPHASIS_MS = 240L;

    private static final float DEFAULT_ANIMATOR_SCALE = 1f;
    private static final float REDUCED_MOTION_THRESHOLD = 0.01f;

    private MeoMeoMotion() {
    }

    /** Reads Android's platform animator scale, using the platform default if unavailable. */
    public static float animatorDurationScale(ContentResolver resolver) {
        if (resolver == null) return DEFAULT_ANIMATOR_SCALE;
        try {
            float value = Settings.Global.getFloat(
                    resolver, Settings.Global.ANIMATOR_DURATION_SCALE);
            if (Float.isNaN(value) || Float.isInfinite(value) || value < 0f) {
                return DEFAULT_ANIMATOR_SCALE;
            }
            return value;
        } catch (Settings.SettingNotFoundException unavailable) {
            return DEFAULT_ANIMATOR_SCALE;
        }
    }

    public static boolean isReducedMotion(ContentResolver resolver) {
        return animatorDurationScale(resolver) < REDUCED_MOTION_THRESHOLD;
    }

    /** Applies the system scale, returning zero when reduced motion is enabled. */
    public static long durationMillis(long normalDurationMillis, ContentResolver resolver) {
        if (normalDurationMillis <= 0L) return 0L;
        float scale = animatorDurationScale(resolver);
        if (scale < REDUCED_MOTION_THRESHOLD) return 0L;
        double scaled = normalDurationMillis * (double) scale;
        if (scaled >= Long.MAX_VALUE) return Long.MAX_VALUE;
        return Math.max(0L, Math.round(scaled));
    }
}
