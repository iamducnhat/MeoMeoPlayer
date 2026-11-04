package com.android.deskclock;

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

import org.xmlpull.v1.XmlPullParser;
import org.xmlpull.v1.XmlPullParserException;

import java.io.IOException;

import dev.meomeoplayer.ui.MeoMeoContinuousCornerDrawable;

/**
 * DeskClock's bounded snooze/dismiss action background.
 *
 * The shared drawable intentionally has resource-theme defaults for generic callers. This app
 * binding supplies the authored white fill and zero stroke explicitly, so an XML tint attribute
 * cannot silently leave the action with the neutral fallback and default outline.
 */
public final class MeoMeoAlarmActionDrawable extends Drawable {
    private static final float CORNER_RADIUS_DP = 28f;

    private MeoMeoContinuousCornerDrawable delegate;
    private Resources resources;
    private int alpha = 255;
    private ColorFilter colorFilter;
    private ColorStateList tintList;
    private PorterDuff.Mode tintMode = PorterDuff.Mode.SRC_IN;

    public MeoMeoAlarmActionDrawable() {
        delegate = create(Color.WHITE, 1f);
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
        if (resources == null) {
            throw new IllegalArgumentException("DeskClock action drawable requires resources");
        }
        this.resources = resources;
        float density = resources.getDisplayMetrics().density;
        if (!(density > 0f) || Float.isNaN(density) || Float.isInfinite(density)) {
            throw new IllegalArgumentException("DeskClock action drawable requires finite density");
        }
        int white = resources.getColor(android.R.color.white, theme);
        delegate = create(white, CORNER_RADIUS_DP * density);
        delegate.setBounds(getBounds());
        delegate.setState(getState());
        delegate.setAlpha(alpha);
        applyColorFilter();
        invalidateSelf();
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
