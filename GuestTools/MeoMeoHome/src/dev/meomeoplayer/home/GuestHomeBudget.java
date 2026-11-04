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

    /**
     * Returns the minimum cell width that the launcher should try to give a
     * native label.  The measured value comes from one stable launcher
     * caption, not from the longest installed application name.  The upper
     * bound is intentional: two-line labels are still allowed to wrap, and a
     * single unusually wide caption must not turn a normal five-column Home
     * into a two-column grid.
     *
     * <p>The touch target remains an independent lower bound.  This helper is
     * pure so the Android TextView measurement policy can be regression-tested
     * without an emulator.</p>
     */
    public static int boundedReadableCellWidthPx(
            int measuredLabelWidthPx,
            int labelHorizontalPaddingPx,
            int minimumTileWidthPx,
            int maximumReadableCellWidthPx) {
        int minimum = Math.max(1, minimumTileWidthPx);
        int maximum = Math.max(minimum, maximumReadableCellWidthPx);
        int label = Math.max(0, measuredLabelWidthPx);
        int padding = Math.max(0, labelHorizontalPaddingPx);
        long measuredCell = (long) label + (long) padding * 2L;
        int desired = measuredCell > Integer.MAX_VALUE
                ? Integer.MAX_VALUE : (int) measuredCell;
        return Math.max(minimum, Math.min(maximum, desired));
    }

    /**
     * Computes the readable-cell cap for the current accessibility scale.
     *
     * <p>The cap is derived from the number of columns the supported layout
     * should be able to give a scaled caption: normal metrics retain the
     * maximum column count, while larger native text metrics progressively
     * reserve a three-column target. The cap is therefore tied to the actual
     * viewport and spacing instead of an arbitrary global dp ceiling. The
     * caller still supplies the measured native caption to
     * {@link #adaptiveColumnCount(int, int, int, int, int, int, int)}.</p>
     *
     * <p>This method changes no font or density configuration. It only gives
     * the layout policy a bounded cell width against which the real
     * TextView measurement can be compared.</p>
     */
    public static int fontAwareReadableCellWidthCapPx(
            int availableWidthPx,
            int maximumColumns,
            int spacingPx,
            int minimumTileWidthPx,
            float fontScale) {
        int maximum = Math.max(1, maximumColumns);
        int minimum = Math.max(1, minimumTileWidthPx);
        int available = Math.max(0, availableWidthPx);
        int spacing = Math.max(0, spacingPx);
        float scale = fontScale > 1f
                && !Float.isNaN(fontScale)
                && !Float.isInfinite(fontScale)
                ? fontScale : 1f;

        int preferredColumns = Math.round(maximum / scale);
        int minimumReadableColumns = Math.min(maximum, maximum >= 3 ? 3 : maximum);
        int targetColumns = Math.max(
                minimumReadableColumns,
                Math.min(maximum, Math.max(1, preferredColumns)));
        long gaps = (long) Math.max(0, targetColumns - 1) * (long) spacing;
        long remaining = (long) available - gaps;
        int cap = remaining > 0 && remaining / targetColumns <= Integer.MAX_VALUE
                ? (int) (remaining / targetColumns) : minimum;
        return Math.max(minimum, cap);
    }

    /**
     * Chooses a bounded column count from the actual laid-out width.
     * Readability is preferred while the 48dp target remains a hard floor.
     * When a readable reference cell would otherwise leave only one or two
     * columns, three target-sized cells are retained whenever they fit; this
     * is the narrow-screen 5 -> 4 -> 3 policy used by MeoMeoHome.
     */
    public static int adaptiveColumnCount(
            int availableWidthPx,
            int maximumColumns,
            int spacingPx,
            int minimumTileWidthPx,
            int measuredLabelWidthPx,
            int labelHorizontalPaddingPx,
            int maximumReadableCellWidthPx) {
        int maximum = Math.max(1, maximumColumns);
        int available = Math.max(0, availableWidthPx);
        int spacing = Math.max(0, spacingPx);
        int minimumTarget = Math.max(1, minimumTileWidthPx);
        int readable = boundedReadableCellWidthPx(
                measuredLabelWidthPx,
                labelHorizontalPaddingPx,
                minimumTarget,
                maximumReadableCellWidthPx);

        int columns = maximum;
        while (columns > 1
                && requiredWidth(columns, readable, spacing) > available) {
            columns--;
        }

        int preferredMinimum = Math.min(maximum, 3);
        int twoTargetMinimum = Math.min(maximum, 2);
        if (columns < twoTargetMinimum
                && requiredWidth(twoTargetMinimum, minimumTarget, spacing) <= available) {
            columns = twoTargetMinimum;
        }
        if (columns < preferredMinimum
                && requiredWidth(preferredMinimum, minimumTarget, spacing) <= available) {
            columns = preferredMinimum;
        }
        return columns;
    }

    /**
     * Gives a very small compact launcher its best single-row composition
     * when the complete set of visible tiles fits the measured readable cell.
     * This is intentionally a separate policy from
     * {@link #adaptiveColumnCount}: the readable-cell calculation remains the
     * authority even for the four-app default Home. A 48dp touch target by
     * itself is not evidence that a scaled label will fit in the candidate
     * cell.
     *
     * <p>The method never reduces the current column count, never increases
     * it beyond the caller's compact cap, and never violates the minimum
     * touch target. Returning {@code currentColumns} means the caller should
     * keep its normal adaptive layout and expose remaining rows through
     * scrolling. The readable width is supplied by the caller because only
     * the Android TextView measurement knows the current localized font
     * metrics.</p>
     */
    public static int compactSingleRowColumnCount(
            int itemCount,
            int currentColumns,
            int compactMaximumColumns,
            int availableWidthPx,
            int spacingPx,
            int minimumTileWidthPx,
            int readableCellWidthPx) {
        int current = Math.max(1, currentColumns);
        int maximum = Math.max(current, compactMaximumColumns);
        int items = Math.max(0, itemCount);
        if (items == 0 || items > maximum || current >= maximum) {
            return current;
        }
        int available = Math.max(0, availableWidthPx);
        int spacing = Math.max(0, spacingPx);
        int minimum = Math.max(1, minimumTileWidthPx);
        int candidate = Math.max(current, items);
        int readable = Math.max(minimum, readableCellWidthPx);
        long required = requiredWidth(candidate, readable, spacing);
        return required <= available ? candidate : current;
    }

    private static long requiredWidth(int columns, int tileWidth, int spacing) {
        return (long) columns * (long) tileWidth
                + (long) Math.max(0, columns - 1) * (long) spacing;
    }
}
