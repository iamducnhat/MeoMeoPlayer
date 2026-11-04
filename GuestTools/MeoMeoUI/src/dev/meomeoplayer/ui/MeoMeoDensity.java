package dev.meomeoplayer.ui;

import android.content.res.Resources;
import android.util.TypedValue;

/** Density helpers shared by native guest surfaces. */
public final class MeoMeoDensity {
    private MeoMeoDensity() {
    }

    public static int dp(Resources resources, float value) {
        requireFiniteNonNegative(value, "dp");
        return Math.round(value * density(resources));
    }

    /** Converts text in scaled pixels; callers must not clamp the user's scale. */
    public static int sp(Resources resources, float value) {
        requireResources(resources);
        requireFiniteNonNegative(value, "sp");
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_SP, value, resources.getDisplayMetrics()));
    }

    public static float density(Resources resources) {
        if (resources == null) return 1f;
        float value = resources.getDisplayMetrics().density;
        return value > 0f && !Float.isInfinite(value) && !Float.isNaN(value) ? value : 1f;
    }

    /** Returns a physical minimum target while leaving text measurement untouched. */
    public static int minimumTouchTargetPx(Resources resources, float requestedDp) {
        return dp(resources, Math.max(MeoMeoDesignTokens.MIN_TARGET_DP, requestedDp));
    }

    private static void requireResources(Resources resources) {
        if (resources == null) {
            throw new IllegalArgumentException("resources are required");
        }
    }

    private static void requireFiniteNonNegative(float value, String unit) {
        if (Float.isNaN(value) || Float.isInfinite(value) || value < 0f) {
            throw new IllegalArgumentException(unit + " must be finite and non-negative");
        }
    }
}
