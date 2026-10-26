package dev.meomeoplayer.browser;

import java.util.Arrays;

/**
 * Pure identity/epoch guard for asynchronous WebView permission callbacks.
 *
 * <p>A runtime permission result can arrive after navigation, tab close, or a
 * newer request.  The browser must treat that result as stale unless every
 * identity component still matches the request that created it.</p>
 */
final class PermissionGate {
    static final class Token {
        final long sequence;
        final Object tab;
        final Object webView;
        final long navigationEpoch;
        final String origin;
        final String[] resources;

        Token(long sequence, Object tab, Object webView, long navigationEpoch,
                String origin, String[] resources) {
            this.sequence = sequence;
            this.tab = tab;
            this.webView = webView;
            this.navigationEpoch = navigationEpoch;
            this.origin = origin;
            this.resources = resources == null ? new String[0] : resources.clone();
        }
    }

    private PermissionGate() {
    }

    static boolean matches(Token token, Object tab, Object webView, long navigationEpoch,
            String origin, String[] resources) {
        return token != null
                && token.tab == tab
                && token.webView == webView
                && token.navigationEpoch == navigationEpoch
                && equalsExact(token.origin, origin)
                && Arrays.equals(token.resources, resources);
    }

    private static boolean equalsExact(String left, String right) {
        return left == null ? right == null : left.equals(right);
    }
}
