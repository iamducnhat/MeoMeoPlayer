package dev.meomeoplayer.ui;

/** Parameter-level geometry tests; no emulator, rendering surface, or VM is needed. */
public final class MeoMeoCornerGeometryTest {
    private static final float TOLERANCE = 0.0005f;

    private MeoMeoCornerGeometryTest() {
    }

    public static void main(String[] args) {
        smoothingIsAnExplicitProductToken();
        zeroRadiusIsASharpRectangleParameter();
        symmetricCornersShareParameters();
        narrowBudgetsLimitExtentAndSmoothing();
        tangentJoinsAreContinuous();
        independentRadiiStayInsideEveryEdge();
        concentricInsetAndIconMetricsRemainBounded();
        System.out.println("MeoMeoCornerGeometryTest: PASS");
    }

    private static void smoothingIsAnExplicitProductToken() {
        requireClose(0.60f, MeoMeoCornerGeometry.CONTINUOUS_SMOOTHING,
                "shared smoothing token");
        MeoMeoCornerGeometry.CornerPathParams params =
                MeoMeoCornerGeometry.getPathParamsForCorner(20f, 0.60f, 32f, false);
        requireClose(0.60f, params.effectiveSmoothing, "fitted smoothing");
        require(params.p > params.cornerRadius,
                "smoothing extends the corner beyond its explicit radius");
        require(params.arcMeasureDegrees < 90f,
                "smoothing reduces the circular arc section");
        requireThrows(() -> MeoMeoCornerGeometry.getPathParamsForCorner(4f, -0.01f, 8f));
        requireThrows(() -> MeoMeoCornerGeometry.getPathParamsForCorner(4f, 1.01f, 8f));
    }

    private static void zeroRadiusIsASharpRectangleParameter() {
        MeoMeoCornerGeometry.CornerPathParams params =
                MeoMeoCornerGeometry.getPathParamsForCorner(0f, 0.60f, 20f, false);
        requireClose(0f, params.p, "zero-radius extent");
        requireClose(0f, params.arcSectionLength, "zero-radius arc");
        require(!params.hasCorner(), "zero radius has no curved corner");
    }

    private static void symmetricCornersShareParameters() {
        MeoMeoCornerGeometry.NormalizedCorners normalized =
                MeoMeoCornerGeometry.normalizeCornerRadii(200f, 120f,
                        MeoMeoCornerGeometry.CornerRadii.uniform(20f));
        requireClose(normalized.radii.topLeft, normalized.radii.topRight,
                "uniform top radii");
        requireClose(normalized.radii.topRight, normalized.radii.bottomRight,
                "uniform right radii");
        requireClose(normalized.topLeftBudget, normalized.topRightBudget,
                "uniform top budgets");
        MeoMeoCornerGeometry.CornerPathParams a =
                MeoMeoCornerGeometry.getPathParamsForCorner(
                        normalized.radii.topLeft, 0.60f, normalized.topLeftBudget, false);
        MeoMeoCornerGeometry.CornerPathParams b =
                MeoMeoCornerGeometry.getPathParamsForCorner(
                        normalized.radii.bottomRight, 0.60f, normalized.bottomRightBudget, false);
        requireClose(a.a, b.a, "symmetric cubic a");
        requireClose(a.b, b.b, "symmetric cubic b");
        requireClose(a.arcMeasureDegrees, b.arcMeasureDegrees, "symmetric arc measure");
    }

    private static void narrowBudgetsLimitExtentAndSmoothing() {
        MeoMeoCornerGeometry.CornerPathParams params =
                MeoMeoCornerGeometry.getPathParamsForCorner(24f, 0.60f, 24f, false);
        require(params.p <= params.roundingAndSmoothingBudget + TOLERANCE,
                "corner extent must fit the narrow budget");
        require(params.effectiveSmoothing < 0.60f,
                "default budget policy reduces smoothing when it cannot fit");
        requireClose(0f, params.effectiveSmoothing, "radius-at-budget smoothing");
        requireClose(90f, params.arcMeasureDegrees, "radius-at-budget circular arc");

        MeoMeoCornerGeometry.CornerPathParams preserved =
                MeoMeoCornerGeometry.getPathParamsForCorner(24f, 0.60f, 24f, true);
        requireClose(0.60f, preserved.effectiveSmoothing,
                "preserve-smoothing opt-in");
        require(preserved.p <= preserved.roundingAndSmoothingBudget + TOLERANCE,
                "preserve-smoothing extent remains bounded");
    }

    private static void tangentJoinsAreContinuous() {
        MeoMeoCornerGeometry.CornerPathParams params =
                MeoMeoCornerGeometry.getPathParamsForCorner(20f, 0.60f, 32f, false);
        float alpha = radians(params.angleAlphaDegrees);
        // At the cubic-to-arc join the cubic derivative is (c,d), while the
        // clockwise arc tangent has direction (cos(alpha), sin(alpha)).
        requireSameDirection(params.c, params.d,
                (float) Math.cos(alpha), (float) Math.sin(alpha),
                "cubic to arc tangent");
        // At the arc-to-cubic join the first outgoing cubic derivative is
        // (d,c), matching the quarter-corner arc tangent.
        requireSameDirection(params.d, params.c,
                (float) Math.sin(alpha), (float) Math.cos(alpha),
                "arc to cubic tangent");
        // The incoming/outgoing straight edges use horizontal/vertical cubic
        // handles, so the line joins are tangent-continuous as well.
        require(params.a >= 0f && params.b >= 0f,
                "straight-to-cubic handles must be non-negative");
    }

    private static void independentRadiiStayInsideEveryEdge() {
        MeoMeoCornerGeometry.NormalizedCorners normalized =
                MeoMeoCornerGeometry.normalizeCornerRadii(90f, 48f,
                        new MeoMeoCornerGeometry.CornerRadii(80f, 12f, 30f, 60f));
        require(normalized.radii.topLeft + normalized.radii.topRight <= 90f + TOLERANCE,
                "top radii fit");
        require(normalized.radii.topRight + normalized.radii.bottomRight <= 48f + TOLERANCE,
                "right radii fit");
        require(normalized.radii.bottomRight + normalized.radii.bottomLeft <= 90f + TOLERANCE,
                "bottom radii fit");
        require(normalized.radii.bottomLeft + normalized.radii.topLeft <= 48f + TOLERANCE,
                "left radii fit");
        require(normalized.radii.topLeft <= normalized.topLeftBudget + TOLERANCE,
                "top-left budget");
    }

    private static void concentricInsetAndIconMetricsRemainBounded() {
        MeoMeoCornerGeometry.CornerRadii parent =
                new MeoMeoCornerGeometry.CornerRadii(20f, 16f, 12f, 8f);
        MeoMeoCornerGeometry.CornerRadii inner =
                MeoMeoCornerGeometry.inset(parent, 12f);
        requireClose(8f, inner.topLeft, "concentric top-left radius");
        requireClose(4f, inner.topRight, "concentric top-right radius");
        requireClose(0f, inner.bottomRight, "concentric bottom-right clamp");
        requireClose(0f, inner.bottomLeft, "concentric bottom-left clamp");
        require("regular".equals(MeoMeoIconMetrics.APP_GLYPH_PREFERRED_WEIGHT),
                "app glyph preferred weight");
        require("bold".equals(MeoMeoIconMetrics.CONTROL_GLYPH_WEIGHT),
                "control glyph weight");
        requireClose(72f, MeoMeoIconMetrics.glyphSizePx(100f, 100f),
                "glyph optical size");
    }

    private static void requireSameDirection(float ax, float ay, float bx, float by,
            String message) {
        float firstLength = (float) Math.sqrt(ax * ax + ay * ay);
        float secondLength = (float) Math.sqrt(bx * bx + by * by);
        require(firstLength > 0f && secondLength > 0f, message + " non-zero");
        float cross = ax * by - ay * bx;
        float dot = ax * bx + ay * by;
        require(Math.abs(cross) <= TOLERANCE * firstLength * secondLength,
                message + " cross-product");
        require(dot > 0f, message + " direction");
    }

    private static float radians(float degrees) {
        return degrees * (float) Math.PI / 180f;
    }

    private static void requireClose(float expected, float actual, String message) {
        if (Math.abs(expected - actual) > TOLERANCE) {
            throw new AssertionError(message + ": expected " + expected + ", actual " + actual);
        }
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }

    private static void requireThrows(Runnable runnable) {
        try {
            runnable.run();
        } catch (IllegalArgumentException expected) {
            return;
        }
        throw new AssertionError("expected IllegalArgumentException");
    }
}
