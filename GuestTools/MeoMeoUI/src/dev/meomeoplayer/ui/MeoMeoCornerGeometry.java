package dev.meomeoplayer.ui;


/**
 * Figma-flavored continuous-corner geometry shared by guest surfaces.
 *
 * <p>The 0.60 value is a product smoothing token. It is not a percentage of
 * the rectangle and it is not claimed to reproduce Apple's private curve. The
 * path uses the documented Figma-squircle construction: straight-to-cubic,
 * circular arc, then cubic-to-straight. The arc measure and cubic controls are
 * derived from the smoothing value, radius, and available edge budget.</p>
 */
public final class MeoMeoCornerGeometry {
    /** Product contract: corner smoothing ranges from 0 through 1. */
    public static final float CONTINUOUS_SMOOTHING = 0.60f;
    public static final float DEFAULT_SMOOTHING_FRACTION = CONTINUOUS_SMOOTHING;

    private static final float EPSILON = 0.000001f;
    private static final float SQRT_TWO = 1.4142135623730951f;

    private MeoMeoCornerGeometry() {
    }

    /** Explicit per-corner radii in top-left, top-right, bottom-right, bottom-left order. */
    public static final class CornerRadii {
        public final float topLeft;
        public final float topRight;
        public final float bottomRight;
        public final float bottomLeft;

        public CornerRadii(float topLeft, float topRight, float bottomRight, float bottomLeft) {
            this.topLeft = nonNegativeFinite(topLeft, "topLeft");
            this.topRight = nonNegativeFinite(topRight, "topRight");
            this.bottomRight = nonNegativeFinite(bottomRight, "bottomRight");
            this.bottomLeft = nonNegativeFinite(bottomLeft, "bottomLeft");
        }

        public static CornerRadii uniform(float radiusPx) {
            return new CornerRadii(radiusPx, radiusPx, radiusPx, radiusPx);
        }
    }

    /**
     * The straight/cubic/arc segment parameters for one corner.
     *
     * <p>{@code p} is the extent from the corner along each adjacent edge.
     * {@code a,b,c,d} are the distances used by the two cubic segments in the
     * Figma-squircle construction. The fields are public immutable values so
     * pure geometry tests can verify joins without rasterizing Android.</p>
     */
    public static final class CornerPathParams {
        public final float cornerRadius;
        public final float requestedSmoothing;
        public final float effectiveSmoothing;
        public final float roundingAndSmoothingBudget;
        public final float a;
        public final float b;
        public final float c;
        public final float d;
        public final float p;
        public final float arcSectionLength;
        public final float arcMeasureDegrees;
        public final float angleAlphaDegrees;

        private CornerPathParams(
                float cornerRadius,
                float requestedSmoothing,
                float effectiveSmoothing,
                float roundingAndSmoothingBudget,
                float a,
                float b,
                float c,
                float d,
                float p,
                float arcSectionLength,
                float arcMeasureDegrees,
                float angleAlphaDegrees) {
            this.cornerRadius = cornerRadius;
            this.requestedSmoothing = requestedSmoothing;
            this.effectiveSmoothing = effectiveSmoothing;
            this.roundingAndSmoothingBudget = roundingAndSmoothingBudget;
            this.a = a;
            this.b = b;
            this.c = c;
            this.d = d;
            this.p = p;
            this.arcSectionLength = arcSectionLength;
            this.arcMeasureDegrees = arcMeasureDegrees;
            this.angleAlphaDegrees = angleAlphaDegrees;
        }

        public boolean hasCorner() {
            return cornerRadius > EPSILON;
        }
    }

    /** Normalized radii and edge budgets used by the path builder. */
    public static final class NormalizedCorners {
        public final CornerRadii radii;
        public final float topLeftBudget;
        public final float topRightBudget;
        public final float bottomRightBudget;
        public final float bottomLeftBudget;

        private NormalizedCorners(CornerRadii radii,
                float topLeftBudget,
                float topRightBudget,
                float bottomRightBudget,
                float bottomLeftBudget) {
            this.radii = radii;
            this.topLeftBudget = topLeftBudget;
            this.topRightBudget = topRightBudget;
            this.bottomRightBudget = bottomRightBudget;
            this.bottomLeftBudget = bottomLeftBudget;
        }

        public float budgetFor(int cornerIndex) {
            switch (cornerIndex) {
                case 0:
                    return topLeftBudget;
                case 1:
                    return topRightBudget;
                case 2:
                    return bottomRightBudget;
                case 3:
                    return bottomLeftBudget;
                default:
                    throw new IllegalArgumentException("corner index must be in [0, 3]");
            }
        }
    }

    /**
     * Calculates Figma-squircle path parameters for one corner.
     *
     * <p>When smoothing cannot fit in the available budget, the default policy
     * reduces the effective smoothing while preserving the explicit radius.
     * Passing {@code preserveSmoothing=true} retains the requested smoothing
     * and shortens the straight-to-corner extent, matching the upstream
     * library's opt-in preserve-smoothing behavior.</p>
     */
    public static CornerPathParams getPathParamsForCorner(float cornerRadius,
            float smoothingFraction, float roundingAndSmoothingBudget) {
        return getPathParamsForCorner(cornerRadius, smoothingFraction,
                roundingAndSmoothingBudget, false);
    }

    public static CornerPathParams getPathParamsForCorner(float cornerRadius,
            float smoothingFraction, float roundingAndSmoothingBudget,
            boolean preserveSmoothing) {
        cornerRadius = nonNegativeFinite(cornerRadius, "cornerRadius");
        requireSmoothing(smoothingFraction);
        if (!isFinite(roundingAndSmoothingBudget) || roundingAndSmoothingBudget < 0f) {
            throw new IllegalArgumentException("corner budget must be finite and non-negative");
        }
        // Keep the public single-corner API safe even when a caller supplies
        // a radius larger than its available extent budget.
        cornerRadius = Math.min(cornerRadius, roundingAndSmoothingBudget);
        if (cornerRadius <= EPSILON || roundingAndSmoothingBudget <= EPSILON) {
            return new CornerPathParams(cornerRadius, smoothingFraction, 0f,
                    Math.max(0f, roundingAndSmoothingBudget),
                    0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f);
        }

        float effectiveSmoothing = smoothingFraction;
        float p = (1f + effectiveSmoothing) * cornerRadius;
        if (!preserveSmoothing) {
            float maximumSmoothing = roundingAndSmoothingBudget / cornerRadius - 1f;
            effectiveSmoothing = clamp(maximumSmoothing, 0f, smoothingFraction);
            p = Math.min((1f + effectiveSmoothing) * cornerRadius,
                    roundingAndSmoothingBudget);
        }

        float arcMeasureDegrees = 90f * (1f - effectiveSmoothing);
        float arcSectionLength = (float) (Math.sin(toRadians(arcMeasureDegrees / 2f))
                * cornerRadius * SQRT_TWO);
        float angleAlphaDegrees = (90f - arcMeasureDegrees) / 2f;
        float p3ToP4Distance = (float) (cornerRadius
                * Math.tan(toRadians(angleAlphaDegrees / 2f)));
        float angleBetaDegrees = 45f * effectiveSmoothing;
        float c = p3ToP4Distance * (float) Math.cos(toRadians(angleBetaDegrees));
        float d = c * (float) Math.tan(toRadians(angleBetaDegrees));
        float b = (p - arcSectionLength - c - d) / 3f;
        float a = 2f * b;

        if (preserveSmoothing && p > roundingAndSmoothingBudget) {
            float p1ToP3MaxDistance = Math.max(0f,
                    roundingAndSmoothingBudget - d - arcSectionLength - c);
            float minA = p1ToP3MaxDistance / 6f;
            float maxB = p1ToP3MaxDistance - minA;
            b = Math.min(b, maxB);
            a = p1ToP3MaxDistance - b;
            p = Math.min(p, roundingAndSmoothingBudget);
        }

        return new CornerPathParams(cornerRadius, smoothingFraction, effectiveSmoothing,
                roundingAndSmoothingBudget, a, b, c, d, p, arcSectionLength,
                arcMeasureDegrees, angleAlphaDegrees);
    }

    /** Distributes independent radii so adjacent rounding/smoothing extents fit. */
    public static NormalizedCorners normalizeCornerRadii(float width, float height,
            CornerRadii requested) {
        if (!isFinite(width) || !isFinite(height) || width <= 0f || height <= 0f) {
            throw new IllegalArgumentException("rectangle dimensions must be positive and finite");
        }
        if (requested == null) {
            throw new IllegalArgumentException("corner radii are required");
        }
        float[] radii = {
                requested.topLeft, requested.topRight,
                requested.bottomRight, requested.bottomLeft
        };
        float[] budgets = {-1f, -1f, -1f, -1f};
        int[] order = {0, 1, 2, 3};
        // Stable insertion-sort keeps equal-radius output deterministic.
        for (int i = 1; i < order.length; i++) {
            int value = order[i];
            int j = i - 1;
            while (j >= 0 && radii[order[j]] < radii[value]) {
                order[j + 1] = order[j--];
            }
            order[j + 1] = value;
        }
        int[][] adjacent = {{1, 3}, {0, 2}, {1, 3}, {2, 0}};
        int[][] sideKind = {{0, 1}, {0, 1}, {1, 0}, {0, 1}};
        for (int index : order) {
            float radius = radii[index];
            float budget = Float.POSITIVE_INFINITY;
            for (int sideIndex = 0; sideIndex < 2; sideIndex++) {
                int adjacentIndex = adjacent[index][sideIndex];
                float adjacentRadius = radii[adjacentIndex];
                float sideLength = sideKind[index][sideIndex] == 0 ? width : height;
                float candidate;
                if (radius <= EPSILON && adjacentRadius <= EPSILON) {
                    candidate = 0f;
                } else if (budgets[adjacentIndex] >= 0f) {
                    candidate = sideLength - budgets[adjacentIndex];
                } else {
                    float sum = radius + adjacentRadius;
                    candidate = sum <= EPSILON ? sideLength
                            : (radius / sum) * sideLength;
                }
                budget = Math.min(budget, candidate);
            }
            budget = Math.max(0f, Math.min(budget, Math.min(width, height)));
            budgets[index] = budget;
            radii[index] = Math.min(radius, budget);
        }
        return new NormalizedCorners(
                new CornerRadii(radii[0], radii[1], radii[2], radii[3]),
                budgets[0], budgets[1], budgets[2], budgets[3]);
    }

    /** Returns the concentric child radii for an aligned inset. */
    public static CornerRadii inset(CornerRadii parent, float insetPx) {
        if (parent == null) {
            throw new IllegalArgumentException("parent radii are required");
        }
        insetPx = nonNegativeFinite(insetPx, "inset");
        return new CornerRadii(
                Math.max(0f, parent.topLeft - insetPx),
                Math.max(0f, parent.topRight - insetPx),
                Math.max(0f, parent.bottomRight - insetPx),
                Math.max(0f, parent.bottomLeft - insetPx));
    }

    public static void requireSmoothing(float smoothingFraction) {
        if (!isFinite(smoothingFraction) || smoothingFraction < 0f || smoothingFraction > 1f) {
            throw new IllegalArgumentException("smoothing fraction must be in [0, 1]");
        }
    }

    private static float toRadians(float degrees) {
        return degrees * (float) Math.PI / 180f;
    }

    private static float clamp(float value, float lower, float upper) {
        return Math.max(lower, Math.min(upper, value));
    }

    private static float nonNegativeFinite(float value, String name) {
        if (!isFinite(value) || value < 0f) {
            throw new IllegalArgumentException(name + " must be finite and non-negative");
        }
        return value;
    }

    private static boolean isFinite(float value) {
        return !Float.isNaN(value) && !Float.isInfinite(value);
    }
}
