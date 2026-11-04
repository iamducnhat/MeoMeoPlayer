package dev.meomeoplayer.ui;

/** Color compositing arithmetic shared by the native guest drawables. */
public final class MeoMeoColorMath {
    private MeoMeoColorMath() { }

    /** Modulates the original color alpha without changing its authored translucency. */
    public static int modulatedAlpha(int argb, int drawableAlpha) {
        int boundedAlpha = Math.max(0, Math.min(255, drawableAlpha));
        return (((argb >>> 24) * boundedAlpha) + 127) / 255;
    }
}
