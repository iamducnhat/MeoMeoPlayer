package dev.meomeoplayer.ui;

/** Shared density-independent spacing, radii, and semantic color tokens. */
public final class MeoMeoDesignTokens {
    public static final int SPACE_4_DP = 4;
    public static final int SPACE_8_DP = 8;
    public static final int SPACE_12_DP = 12;
    public static final int SPACE_16_DP = 16;
    public static final int SPACE_24_DP = 24;

    public static final int COMPACT_PAGE_INSET_DP = 16;
    public static final int REGULAR_PAGE_INSET_DP = 20;
    public static final int NARROW_DIALOG_INSET_DP = 12;
    public static final int COMPACT_DIALOG_INSET_DP = 16;
    public static final int REGULAR_DIALOG_INSET_DP = 24;
    public static final int COMPACT_SURFACE_RADIUS_DP = 22;
    public static final int REGULAR_SURFACE_RADIUS_DP = 28;
    public static final int ROW_RADIUS_DP = 18;
    public static final int CONTROL_RADIUS_DP = 16;
    public static final int COMPACT_CONTROL_RADIUS_DP = 14;
    public static final int MIN_TARGET_DP = 48;
    public static final int MIN_TOUCH_TARGET_DP = MIN_TARGET_DP;
    public static final int COMPACT_CARD_PADDING_DP = 14;
    public static final int REGULAR_CARD_PADDING_DP = 16;
    public static final float CORNER_SMOOTHING_FRACTION =
            MeoMeoCornerGeometry.CONTINUOUS_SMOOTHING;

    /** A named semantic surface, with a separate opaque/translucent choice. */
    public enum SurfaceRole {
        SURFACE,
        CONTAINER,
        CONTAINER_HIGH
    }

    private static final int LIGHT_SURFACE = 0xFFF9F7FB;
    private static final int LIGHT_CONTAINER = 0xFFF0ECF3;
    private static final int LIGHT_CONTAINER_HIGH = 0xFFE5DFE9;
    private static final int LIGHT_ON_SURFACE = 0xFF1B1B1F;
    private static final int LIGHT_ON_SURFACE_VARIANT = 0xFF625D66;
    private static final int LIGHT_ACCENT = 0xFF6750A4;

    private static final int DARK_SURFACE = 0xFF1B1B1F;
    private static final int DARK_CONTAINER = 0xFF25232A;
    private static final int DARK_CONTAINER_HIGH = 0xFF302D35;
    private static final int DARK_ON_SURFACE = 0xFFE7E1E9;
    private static final int DARK_ON_SURFACE_VARIANT = 0xFFCAC4D0;
    private static final int DARK_ACCENT = 0xFFD0BCFF;

    private static final int TRANSLUCENT_SURFACE_ALPHA = 224;
    private static final int TRANSLUCENT_CONTAINER_ALPHA = 232;
    private static final int TRANSLUCENT_CONTAINER_HIGH_ALPHA = 240;

    private MeoMeoDesignTokens() {
    }

    public static int pageInsetDp(boolean compact) {
        return compact ? COMPACT_PAGE_INSET_DP : REGULAR_PAGE_INSET_DP;
    }

    public static int surfaceRadiusDp(boolean compact) {
        return compact ? COMPACT_SURFACE_RADIUS_DP : REGULAR_SURFACE_RADIUS_DP;
    }

    public static int cardPaddingDp(boolean compact) {
        return compact ? COMPACT_CARD_PADDING_DP : REGULAR_CARD_PADDING_DP;
    }

    public static int controlRadiusDp(boolean compact) {
        return compact ? COMPACT_CONTROL_RADIUS_DP : CONTROL_RADIUS_DP;
    }

    public static int surfaceColor(SurfaceRole role, boolean dark, boolean translucent) {
        int color;
        int translucentAlpha;
        if (dark) {
            switch (role) {
                case CONTAINER:
                    color = DARK_CONTAINER;
                    translucentAlpha = TRANSLUCENT_CONTAINER_ALPHA;
                    break;
                case CONTAINER_HIGH:
                    color = DARK_CONTAINER_HIGH;
                    translucentAlpha = TRANSLUCENT_CONTAINER_HIGH_ALPHA;
                    break;
                case SURFACE:
                default:
                    color = DARK_SURFACE;
                    translucentAlpha = TRANSLUCENT_SURFACE_ALPHA;
                    break;
            }
        } else {
            switch (role) {
                case CONTAINER:
                    color = LIGHT_CONTAINER;
                    translucentAlpha = TRANSLUCENT_CONTAINER_ALPHA;
                    break;
                case CONTAINER_HIGH:
                    color = LIGHT_CONTAINER_HIGH;
                    translucentAlpha = TRANSLUCENT_CONTAINER_HIGH_ALPHA;
                    break;
                case SURFACE:
                default:
                    color = LIGHT_SURFACE;
                    translucentAlpha = TRANSLUCENT_SURFACE_ALPHA;
                    break;
            }
        }
        return translucent ? withAlpha(color, translucentAlpha) : withAlpha(color, 255);
    }

    public static int onSurfaceColor(boolean dark) {
        return dark ? DARK_ON_SURFACE : LIGHT_ON_SURFACE;
    }

    public static int onSurfaceVariantColor(boolean dark) {
        return dark ? DARK_ON_SURFACE_VARIANT : LIGHT_ON_SURFACE_VARIANT;
    }

    public static int accentColor(boolean dark) {
        return dark ? DARK_ACCENT : LIGHT_ACCENT;
    }

    public static int withAlpha(int color, int alpha) {
        if (alpha < 0 || alpha > 255) {
            throw new IllegalArgumentException("alpha must be in [0, 255]");
        }
        return (color & 0x00FFFFFF) | (alpha << 24);
    }
}
