package com.android.documentsui;

import android.content.res.ColorStateList;
import android.content.res.Resources;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ColorFilter;
import android.graphics.Outline;
import android.graphics.PorterDuff;
import android.graphics.PorterDuffColorFilter;
import android.graphics.Rect;
import android.graphics.drawable.Drawable;
import android.util.AttributeSet;
import android.util.TypedValue;

import org.xmlpull.v1.XmlPullParser;
import org.xmlpull.v1.XmlPullParserException;

import java.io.IOException;

import dev.meomeoplayer.ui.MeoMeoContinuousCornerDrawable;

/**
 * Material 3 inspector bottom-sheet top band.
 *
 * This wrapper resolves the DocumentsUI theme's colorSurfaceContainerLow typed attribute and the
 * app's R.dimen.bottom_sheet_dialog_radius before constructing the shared path. The generated
 * DocumentsUI R class can vary in whether dependency attrs are emitted, so the attr lookup uses
 * the compiled local/dependency resource table and then resolves the same R.attr through Theme.
 * It avoids the shared drawable's generic XML defaults, which do not represent this panel's
 * semantic surface.
 */
public final class MeoMeoBottomSheetDrawable extends Drawable {
    private static final String SURFACE_CONTAINER_LOW = "colorSurfaceContainerLow";

    private MeoMeoContinuousCornerDrawable delegate;
    private Resources resources;
    private int alpha = 255;
    private ColorFilter colorFilter;
    private ColorStateList tintList;
    private PorterDuff.Mode tintMode = PorterDuff.Mode.SRC_IN;

    public MeoMeoBottomSheetDrawable() {
        delegate = create(Color.TRANSPARENT, 1f);
    }

    @Override
    public void inflate(Resources resources, XmlPullParser parser, AttributeSet attributes,
            Resources.Theme theme) throws XmlPullParserException, IOException {
        super.inflate(resources, parser, attributes, theme);
        configure(resources, theme);
    }

    @Override
    public boolean canApplyTheme() {
        return true;
    }

    @Override
    public void applyTheme(Resources.Theme theme) {
        super.applyTheme(theme);
        configure(theme == null ? resources : theme.getResources(), theme);
    }

    @Override
    public void draw(Canvas canvas) {
        delegate.draw(canvas);
    }

    @Override
    protected void onBoundsChange(Rect bounds) {
        super.onBoundsChange(bounds);
        delegate.setBounds(bounds);
    }

    @Override
    public void setAlpha(int alpha) {
        this.alpha = Math.max(0, Math.min(255, alpha));
        delegate.setAlpha(this.alpha);
        invalidateSelf();
    }

    @Override
    public int getAlpha() {
        return alpha;
    }

    @Override
    public void setColorFilter(ColorFilter colorFilter) {
        this.colorFilter = colorFilter;
        applyColorFilter();
    }

    @Override
    public void setTintList(ColorStateList tint) {
        tintList = tint;
        applyColorFilter();
    }

    @Override
    public void setTintMode(PorterDuff.Mode mode) {
        tintMode = mode == null ? PorterDuff.Mode.SRC_IN : mode;
        applyColorFilter();
    }

    @Override
    protected boolean onStateChange(int[] state) {
        boolean changed = super.onStateChange(state);
        if (delegate.setState(state)) changed = true;
        if (tintList != null) {
            applyColorFilter();
            changed = true;
        }
        return changed;
    }

    @Override
    public boolean isStateful() {
        return (tintList != null && tintList.isStateful()) || delegate.isStateful();
    }

    @Override
    public int getOpacity() {
        return delegate.getOpacity();
    }

    @Override
    public boolean getPadding(Rect padding) {
        return delegate.getPadding(padding);
    }

    @Override
    public void getOutline(Outline outline) {
        delegate.getOutline(outline);
    }

    @Override
    public boolean setVisible(boolean visible, boolean restart) {
        boolean changed = super.setVisible(visible, restart);
        return delegate.setVisible(visible, restart) || changed;
    }

    private void configure(Resources resources, Resources.Theme theme) {
        if (resources == null || theme == null) {
            throw new IllegalArgumentException("DocumentsUI bottom sheet drawable requires a theme");
        }
        this.resources = resources;
        int fillColor = resolveSurfaceContainerLow(resources, theme);
        int radiusId = R.dimen.bottom_sheet_dialog_radius;
        float radiusPx = resources.getDimension(radiusId);
        if (!(radiusPx >= 0f) || Float.isNaN(radiusPx) || Float.isInfinite(radiusPx)) {
            throw new IllegalStateException("invalid DocumentsUI bottom_sheet_dialog_radius");
        }
        delegate = create(fillColor, radiusPx);
        delegate.setBounds(getBounds());
        delegate.setState(getState());
        delegate.setAlpha(alpha);
        applyColorFilter();
        invalidateSelf();
    }

    private static int resolveSurfaceContainerLow(Resources resources, Resources.Theme theme) {
        int attrId = resources.getIdentifier(SURFACE_CONTAINER_LOW, "attr", "com.android.documentsui");
        if (attrId == 0) {
            attrId = resources.getIdentifier(SURFACE_CONTAINER_LOW, "attr", "com.google.android.material");
        }
        if (attrId == 0) {
            attrId = resources.getIdentifier(SURFACE_CONTAINER_LOW, "attr", "android");
        }
        if (attrId == 0) {
            throw new IllegalStateException("missing DocumentsUI R.attr.colorSurfaceContainerLow");
        }
        TypedValue value = new TypedValue();
        if (!theme.resolveAttribute(attrId, value, true)) {
            throw new IllegalStateException("unresolved DocumentsUI R.attr.colorSurfaceContainerLow");
        }
        if (value.type >= TypedValue.TYPE_FIRST_COLOR_INT && value.type <= TypedValue.TYPE_LAST_COLOR_INT) {
            return value.data;
        }
        if (value.resourceId != 0) {
            return resources.getColor(value.resourceId, theme);
        }
        throw new IllegalStateException("DocumentsUI colorSurfaceContainerLow is not a color");
    }

    private MeoMeoContinuousCornerDrawable create(int fillColor, float radiusPx) {
        return MeoMeoContinuousCornerDrawable.create(fillColor, radiusPx, Color.TRANSPARENT, 0f);
    }

    private void applyColorFilter() {
        if (delegate == null) return;
        ColorFilter effective = colorFilter;
        if (tintList != null) {
            int tint = tintList.getColorForState(getState(), tintList.getDefaultColor());
            effective = new PorterDuffColorFilter(tint, tintMode);
        }
        delegate.setColorFilter(effective);
        invalidateSelf();
    }
}
