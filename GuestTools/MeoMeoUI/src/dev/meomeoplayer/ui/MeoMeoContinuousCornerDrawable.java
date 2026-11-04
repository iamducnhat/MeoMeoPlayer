package dev.meomeoplayer.ui;

import android.content.res.Configuration;
import android.content.res.Resources;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ColorFilter;
import android.graphics.Outline;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.graphics.RectF;
import android.graphics.drawable.Drawable;
import android.util.AttributeSet;

import org.xmlpull.v1.XmlPullParser;
import org.xmlpull.v1.XmlPullParserException;

import java.io.IOException;

/** The shared continuous-corner drawable used by all MeoMeo UI surfaces. */
public final class MeoMeoContinuousCornerDrawable extends Drawable {
    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.DITHER_FLAG);
    private final Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.DITHER_FLAG);
    private final Path path = new Path();
    private final RectF pathBounds = new RectF();
    private float radiusPx;
    private float smoothingFraction = MeoMeoCornerGeometry.CONTINUOUS_SMOOTHING;
    private int fillColor = Color.TRANSPARENT;
    private int strokeColor = Color.TRANSPARENT;
    private float strokeWidthPx;
    private int alpha = 255;
    private ColorFilter colorFilter;
    private boolean pathDirty = true;
    private boolean usesThemeDefaults;

    /** Convenience constructor for callers supplying their resource theme. */
    public MeoMeoContinuousCornerDrawable(Resources resources, Resources.Theme theme) {
        fillPaint.setStyle(Paint.Style.FILL);
        strokePaint.setStyle(Paint.Style.STROKE);
        strokePaint.setStrokeJoin(Paint.Join.ROUND);
        strokePaint.setStrokeCap(Paint.Cap.ROUND);
        if (resources != null) applyResourceDefaults(resources, theme);
        applyPaintState();
    }

    private void applyResourceDefaults(Resources resources, Resources.Theme theme) {
        if (resources != null) {
            boolean dark = (resources.getConfiguration().uiMode
                    & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
            fillColor = resolveColor(resources, theme,
                    dark ? "system_neutral1_800" : "system_neutral1_0",
                    dark ? Color.rgb(30, 30, 36) : Color.WHITE);
            strokeColor = resolveColor(resources, theme,
                    dark ? "system_neutral2_700" : "system_neutral2_100",
                    dark ? Color.rgb(86, 84, 94) : Color.rgb(226, 223, 230));
            strokeWidthPx = MeoMeoDensity.density(resources);
            radiusPx = 28f * MeoMeoDensity.density(resources);
        }
    }

    public MeoMeoContinuousCornerDrawable() {
        this(null, null);
    }

    /** DrawableInflater constructs custom drawables with the no-argument constructor. */
    @Override
    public void inflate(Resources resources, XmlPullParser parser, AttributeSet attributes,
            Resources.Theme theme) throws XmlPullParserException, IOException {
        super.inflate(resources, parser, attributes, theme);
        usesThemeDefaults = true;
        applyResourceDefaults(resources, theme);
        applyPaintState();
        pathDirty = true;
    }

    @Override
    public boolean canApplyTheme() {
        return usesThemeDefaults;
    }

    @Override
    public void applyTheme(Resources.Theme theme) {
        super.applyTheme(theme);
        if (usesThemeDefaults && theme != null) {
            applyResourceDefaults(theme.getResources(), theme);
            applyPaintState();
            pathDirty = true;
            invalidateSelf();
        }
    }

    public static MeoMeoContinuousCornerDrawable create(int fillColor, float radiusPx,
            int strokeColor, float strokeWidthPx) {
        MeoMeoContinuousCornerDrawable drawable = new MeoMeoContinuousCornerDrawable();
        drawable.fillColor = fillColor;
        drawable.radiusPx = nonNegative(radiusPx, "radiusPx");
        drawable.strokeColor = strokeColor;
        drawable.strokeWidthPx = nonNegative(strokeWidthPx, "strokeWidthPx");
        drawable.applyPaintState();
        drawable.pathDirty = true;
        return drawable;
    }

    public void setRadiusPx(float radiusPx) {
        this.radiusPx = nonNegative(radiusPx, "radiusPx");
        pathDirty = true;
        invalidateSelf();
    }

    public float getRadiusPx() {
        return radiusPx;
    }

    public void setSmoothingFraction(float smoothingFraction) {
        MeoMeoCornerGeometry.requireSmoothing(smoothingFraction);
        this.smoothingFraction = smoothingFraction;
        pathDirty = true;
        invalidateSelf();
    }

    public float getSmoothingFraction() {
        return smoothingFraction;
    }

    /** Returns a copy of the current convex path for diagnostics or custom drawing. */
    public Path copyPath() {
        ensurePath();
        return new Path(path);
    }

    /** Saves the canvas and clips custom content to this drawable's path. */
    public int saveForClip(Canvas canvas) {
        ensurePath();
        int saveCount = canvas.save();
        canvas.clipPath(path);
        return saveCount;
    }

    /** Returns a concentric aligned child path with radius reduced by the inset. */
    public Path createInnerPath(float insetPx) {
        insetPx = nonNegative(insetPx, "insetPx");
        ensurePath();
        Path innerPath = new Path();
        if (pathBounds.width() <= 2f * insetPx || pathBounds.height() <= 2f * insetPx) {
            return innerPath;
        }
        RectF innerBounds = new RectF(pathBounds.left + insetPx, pathBounds.top + insetPx,
                pathBounds.right - insetPx, pathBounds.bottom - insetPx);
        MeoMeoCornerPath.addContinuousRoundRect(innerPath, innerBounds,
                MeoMeoCornerGeometry.CornerRadii.uniform(Math.max(0f, radiusPx - insetPx)),
                smoothingFraction, false);
        return innerPath;
    }

    @Override
    public void draw(Canvas canvas) {
        ensurePath();
        if (path.isEmpty()) return;
        if (fillColor != Color.TRANSPARENT) canvas.drawPath(path, fillPaint);
        if (strokeColor != Color.TRANSPARENT && strokeWidthPx > 0f) {
            canvas.drawPath(path, strokePaint);
        }
    }

    @Override
    protected void onBoundsChange(Rect bounds) {
        super.onBoundsChange(bounds);
        pathDirty = true;
        path.reset();
    }

    @Override
    public void setAlpha(int alpha) {
        this.alpha = Math.max(0, Math.min(255, alpha));
        applyPaintState();
        invalidateSelf();
    }

    @Override
    public int getAlpha() {
        return alpha;
    }

    @Override
    public void setColorFilter(ColorFilter colorFilter) {
        this.colorFilter = colorFilter;
        applyPaintState();
        invalidateSelf();
    }

    @Override
    public int getOpacity() {
        // Rounded corners leave part of the drawable's rectangular bounds uncovered.
        return PixelFormat.TRANSLUCENT;
    }

    @Override
    public boolean getPadding(Rect padding) {
        padding.set(0, 0, 0, 0);
        return false;
    }

    /** API 36 uses the path outline for hardware clipping and elevation. */
    @Override
    public void getOutline(Outline outline) {
        ensurePath();
        if (path.isEmpty()) {
            outline.setEmpty();
            return;
        }
        outline.setPath(path);
        outline.setAlpha(MeoMeoColorMath.modulatedAlpha(fillColor, alpha) / 255f);
    }

    private void ensurePath() {
        if (!pathDirty) return;
        path.reset();
        Rect bounds = getBounds();
        if (bounds.isEmpty()) {
            pathBounds.setEmpty();
            pathDirty = false;
            return;
        }
        float inset = strokeColor == Color.TRANSPARENT || strokeWidthPx <= 0f
                ? 0f : strokeWidthPx / 2f;
        pathBounds.set(bounds.left + inset, bounds.top + inset,
                bounds.right - inset, bounds.bottom - inset);
        if (pathBounds.width() > 0f && pathBounds.height() > 0f) {
            MeoMeoCornerPath.addContinuousRoundRect(path, pathBounds,
                    MeoMeoCornerGeometry.CornerRadii.uniform(radiusPx),
                    smoothingFraction, false);
        }
        pathDirty = false;
    }

    private void applyPaintState() {
        fillPaint.setColor(fillColor);
        fillPaint.setAlpha(MeoMeoColorMath.modulatedAlpha(fillColor, alpha));
        fillPaint.setColorFilter(colorFilter);
        strokePaint.setColor(strokeColor);
        strokePaint.setStrokeWidth(strokeWidthPx);
        strokePaint.setAlpha(MeoMeoColorMath.modulatedAlpha(strokeColor, alpha));
        strokePaint.setColorFilter(colorFilter);
    }

    private static int resolveColor(Resources resources, Resources.Theme theme,
            String name, int fallback) {
        int id = resources.getIdentifier(name, "color", "android");
        if (id == 0) return fallback;
        try {
            return resources.getColor(id, theme);
        } catch (RuntimeException ignored) {
            return fallback;
        }
    }

    private static float nonNegative(float value, String name) {
        if (Float.isNaN(value) || Float.isInfinite(value) || value < 0f) {
            throw new IllegalArgumentException(name + " must be finite and non-negative");
        }
        return value;
    }
}
