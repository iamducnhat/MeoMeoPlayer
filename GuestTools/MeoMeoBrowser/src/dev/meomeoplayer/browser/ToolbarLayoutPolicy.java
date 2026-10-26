package dev.meomeoplayer.browser;

/**
 * Pure layout policy for the browser's navigation chrome.
 *
 * <p>The policy is expressed in dp so it can be tested without an Android
 * runtime.  A short viewport keeps one address row and exposes navigation
 * actions through the overflow menu; a narrow but taller viewport can retain
 * the separate navigation row.</p>
 */
final class ToolbarLayoutPolicy {
    private ToolbarLayoutPolicy() {
    }

    static boolean isCompactWidth(float widthDp) {
        return widthDp > 0f && widthDp < 520f;
    }

    static boolean isSingleAddressRow(float usableHeightDp) {
        return usableHeightDp > 0f && usableHeightDp < 320f;
    }

    static boolean shouldCollapseActions(boolean compactWidth, float usableHeightDp) {
        return compactWidth
                || (usableHeightDp > 0f && usableHeightDp < 400f);
    }
}
