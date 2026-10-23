package dev.meomeoplayer.home;

/**
 * Pure layout math shared by the compact Home implementation and its
 * regression tests. The result is the visual icon size that can fit in one
 * complete grid tile after the native, font-scaled label and the tile's
 * measured padding have been accounted for.
 *
 * <p>The method deliberately leaves the touch target to the caller. A small
 * glyph is allowed to live inside a full-size tile; accessibility font scale
 * and the five-column hit areas therefore remain independent of the visual
 * icon size.</p>
 */
public final class GuestHomeBudget {
    private GuestHomeBudget() {
    }

    /**
     * Computes the bounded visual icon size in dp.
     *
     * @param viewportHeightDp the actual compact scroll viewport height
     * @param gridPaddingTopDp GridView top edge padding
     * @param gridPaddingBottomDp GridView bottom edge padding
     * @param labelHeightDp measured native TextView height at the current
     *                      accessibility font scale
     * @param labelTopMarginDp the margin between the glyph and the label
     * @param tileVerticalPaddingDp the tile's top and bottom padding together
     * @param baselineIconDp the normal compact glyph size
     * @param minimumIconDp the smallest legible compact glyph size
     */
    public static int visualIconDpForViewport(
            int viewportHeightDp,
            int gridPaddingTopDp,
            int gridPaddingBottomDp,
            int labelHeightDp,
            int labelTopMarginDp,
            int tileVerticalPaddingDp,
            int baselineIconDp,
            int minimumIconDp) {
        int minimum = Math.max(1, minimumIconDp);
        int baseline = Math.max(minimum, baselineIconDp);
        int available = viewportHeightDp
                - Math.max(0, gridPaddingTopDp)
                - Math.max(0, gridPaddingBottomDp)
                - Math.max(0, labelHeightDp)
                - Math.max(0, labelTopMarginDp)
                - Math.max(0, tileVerticalPaddingDp);
        return Math.max(minimum, Math.min(baseline, available));
    }
}
