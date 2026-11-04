package dev.meomeoplayer.ui;

import android.graphics.Path;
import android.graphics.RectF;

/** Android Path adapter for the pure MeoMeo continuous-corner geometry. */
public final class MeoMeoCornerPath {
    private MeoMeoCornerPath() {
    }

    /** Writes a uniform-radius path using the shared 0.60 smoothing token. */
    public static void addContinuousRoundRect(Path target, RectF bounds,
            float requestedRadiusPx) {
        addContinuousRoundRect(target, bounds,
                MeoMeoCornerGeometry.CornerRadii.uniform(requestedRadiusPx),
                MeoMeoCornerGeometry.CONTINUOUS_SMOOTHING, false);
    }

    /** Writes a per-corner path using the shared 0.60 smoothing token. */
    public static void addContinuousRoundRect(Path target, RectF bounds,
            MeoMeoCornerGeometry.CornerRadii requestedRadii) {
        addContinuousRoundRect(target, bounds, requestedRadii,
                MeoMeoCornerGeometry.CONTINUOUS_SMOOTHING, false);
    }

    /** Writes a per-corner path with explicit smoothing and budget policy. */
    public static void addContinuousRoundRect(Path target, RectF bounds,
            MeoMeoCornerGeometry.CornerRadii requestedRadii,
            float smoothingFraction, boolean preserveSmoothing) {
        if (target == null) {
            throw new IllegalArgumentException("target path is required");
        }
        if (bounds == null) {
            throw new IllegalArgumentException("bounds are required");
        }
        MeoMeoCornerGeometry.requireSmoothing(smoothingFraction);
        target.reset();
        if (bounds.width() <= 0f || bounds.height() <= 0f) {
            return;
        }

        MeoMeoCornerGeometry.NormalizedCorners normalized =
                MeoMeoCornerGeometry.normalizeCornerRadii(
                        bounds.width(), bounds.height(), requestedRadii);
        MeoMeoCornerGeometry.CornerPathParams topLeft =
                MeoMeoCornerGeometry.getPathParamsForCorner(
                        normalized.radii.topLeft, smoothingFraction,
                        normalized.topLeftBudget, preserveSmoothing);
        MeoMeoCornerGeometry.CornerPathParams topRight =
                MeoMeoCornerGeometry.getPathParamsForCorner(
                        normalized.radii.topRight, smoothingFraction,
                        normalized.topRightBudget, preserveSmoothing);
        MeoMeoCornerGeometry.CornerPathParams bottomRight =
                MeoMeoCornerGeometry.getPathParamsForCorner(
                        normalized.radii.bottomRight, smoothingFraction,
                        normalized.bottomRightBudget, preserveSmoothing);
        MeoMeoCornerGeometry.CornerPathParams bottomLeft =
                MeoMeoCornerGeometry.getPathParamsForCorner(
                        normalized.radii.bottomLeft, smoothingFraction,
                        normalized.bottomLeftBudget, preserveSmoothing);

        if (!topLeft.hasCorner() && !topRight.hasCorner()
                && !bottomRight.hasCorner() && !bottomLeft.hasCorner()) {
            target.addRect(bounds, Path.Direction.CW);
            return;
        }

        target.moveTo(bounds.right - topRight.p, bounds.top);
        appendTopRight(target, bounds, topRight);
        target.lineTo(bounds.right, bounds.bottom - bottomRight.p);
        appendBottomRight(target, bounds, bottomRight);
        target.lineTo(bounds.left + bottomLeft.p, bounds.bottom);
        appendBottomLeft(target, bounds, bottomLeft);
        target.lineTo(bounds.left, bounds.top + topLeft.p);
        appendTopLeft(target, bounds, topLeft);
        target.close();
    }

    private static void appendTopRight(Path path, RectF bounds, MeoMeoCornerGeometry.CornerPathParams params) {
        if (!params.hasCorner()) {
            path.lineTo(bounds.right, bounds.top);
            return;
        }
        float startX = bounds.right - params.p;
        path.cubicTo(startX + params.a, bounds.top,
                startX + params.a + params.b, bounds.top,
                bounds.right - params.arcSectionLength - params.d,
                bounds.top + params.d);
        RectF oval = new RectF(bounds.right - 2f * params.cornerRadius,
                bounds.top, bounds.right, bounds.top + 2f * params.cornerRadius);
        path.arcTo(oval, -90f + params.angleAlphaDegrees,
                params.arcMeasureDegrees, false);
        float arcEndX = bounds.right - params.d;
        float arcEndY = bounds.top + params.arcSectionLength + params.d;
        path.cubicTo(bounds.right, arcEndY + params.c,
                bounds.right, arcEndY + params.b + params.c,
                bounds.right, bounds.top + params.p);
    }

    private static void appendBottomRight(Path path, RectF bounds, MeoMeoCornerGeometry.CornerPathParams params) {
        if (!params.hasCorner()) {
            path.lineTo(bounds.right, bounds.bottom);
            return;
        }
        float startY = bounds.bottom - params.p;
        path.cubicTo(bounds.right, startY + params.a,
                bounds.right, startY + params.a + params.b,
                bounds.right - params.d,
                bounds.bottom - params.arcSectionLength - params.d);
        RectF oval = new RectF(bounds.right - 2f * params.cornerRadius,
                bounds.bottom - 2f * params.cornerRadius,
                bounds.right, bounds.bottom);
        path.arcTo(oval, params.angleAlphaDegrees,
                params.arcMeasureDegrees, false);
        float arcEndX = bounds.right - params.arcSectionLength - params.d;
        float arcEndY = bounds.bottom - params.d;
        path.cubicTo(arcEndX - params.c, bounds.bottom,
                arcEndX - params.b - params.c, bounds.bottom,
                bounds.right - params.p, bounds.bottom);
    }

    private static void appendBottomLeft(Path path, RectF bounds, MeoMeoCornerGeometry.CornerPathParams params) {
        if (!params.hasCorner()) {
            path.lineTo(bounds.left, bounds.bottom);
            return;
        }
        float startX = bounds.left + params.p;
        path.cubicTo(startX - params.a, bounds.bottom,
                startX - params.a - params.b, bounds.bottom,
                bounds.left + params.arcSectionLength + params.d,
                bounds.bottom - params.d);
        RectF oval = new RectF(bounds.left, bounds.bottom - 2f * params.cornerRadius,
                bounds.left + 2f * params.cornerRadius, bounds.bottom);
        path.arcTo(oval, 90f + params.angleAlphaDegrees,
                params.arcMeasureDegrees, false);
        float arcEndX = bounds.left + params.d;
        float arcEndY = bounds.bottom - params.arcSectionLength - params.d;
        path.cubicTo(bounds.left, arcEndY - params.c,
                bounds.left, arcEndY - params.b - params.c,
                bounds.left, bounds.bottom - params.p);
    }

    private static void appendTopLeft(Path path, RectF bounds, MeoMeoCornerGeometry.CornerPathParams params) {
        if (!params.hasCorner()) {
            path.lineTo(bounds.left, bounds.top);
            return;
        }
        float startY = bounds.top + params.p;
        path.cubicTo(bounds.left, startY - params.a,
                bounds.left, startY - params.a - params.b,
                bounds.left + params.d,
                bounds.top + params.arcSectionLength + params.d);
        RectF oval = new RectF(bounds.left, bounds.top,
                bounds.left + 2f * params.cornerRadius,
                bounds.top + 2f * params.cornerRadius);
        path.arcTo(oval, 180f + params.angleAlphaDegrees,
                params.arcMeasureDegrees, false);
        float arcEndX = bounds.left + params.arcSectionLength + params.d;
        float arcEndY = bounds.top + params.d;
        path.cubicTo(arcEndX + params.c, bounds.top,
                arcEndX + params.b + params.c, bounds.top,
                bounds.left + params.p, bounds.top);
    }


}
