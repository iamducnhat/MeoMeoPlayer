package dev.meomeoplayer.ui;

/** Shared optical metrics for the small Phosphor guest glyphs. */
public final class MeoMeoIconMetrics {
    public static final int REGULAR_ICON_DP = 24;
    public static final int COMPACT_ICON_DP = 22;

    /** Preferred weight for an app-tile glyph when an official asset exists. */
    public static final String APP_GLYPH_PREFERRED_WEIGHT = "regular";
    /** Existing bold Phosphor vectors remain the control-icon weight. */
    public static final String CONTROL_GLYPH_WEIGHT = "bold";
    public static final float PHOSPHOR_APP_GLYPH_FRACTION = 0.72f;
    public static final float PHOSPHOR_GLYPH_MIN_INSET_DP = 8f;

    private MeoMeoIconMetrics() {
    }

    public static float glyphSizePx(float tileWidthPx, float tileHeightPx) {
        requireFiniteNonNegative(tileWidthPx, "tileWidthPx");
        requireFiniteNonNegative(tileHeightPx, "tileHeightPx");
        return Math.min(tileWidthPx, tileHeightPx) * PHOSPHOR_APP_GLYPH_FRACTION;
    }

    public static float centeredInsetPx(float tileWidthPx, float tileHeightPx) {
        float glyph = glyphSizePx(tileWidthPx, tileHeightPx);
        return Math.max(0f, (Math.min(tileWidthPx, tileHeightPx) - glyph) * 0.5f);
    }

    private static void requireFiniteNonNegative(float value, String name) {
        if (Float.isNaN(value) || Float.isInfinite(value) || value < 0f) {
            throw new IllegalArgumentException(name + " must be finite and non-negative");
        }
    }
}
