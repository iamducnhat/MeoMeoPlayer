package dev.meomeoplayer.browser;

/** Pure async-order regression checks; no Android runtime or WebView needed. */
public final class PermissionGateTest {
    public static void main(String[] args) {
        Object tab = new Object();
        Object webView = new Object();
        String[] camera = {"android.webkit.resource.VIDEO_CAPTURE"};
        PermissionGate.Token first = new PermissionGate.Token(
                1L, tab, webView, 4L, "https://one.example", camera);

        require(PermissionGate.matches(first, tab, webView, 4L,
                "https://one.example", camera), "current record must match");
        require(!PermissionGate.matches(first, tab, webView, 5L,
                "https://one.example", camera), "navigation must stale the record");
        require(!PermissionGate.matches(first, new Object(), webView, 4L,
                "https://one.example", camera), "different tab must stale the record");
        require(!PermissionGate.matches(first, tab, webView, 4L,
                "https://two.example", camera), "different origin must stale the record");
        require(!PermissionGate.matches(first, tab, webView, 4L,
                "https://one.example", new String[] {
                        "android.webkit.resource.AUDIO_CAPTURE"
                }), "different resources must stale the record");

        PermissionGate.Token second = new PermissionGate.Token(
                2L, tab, webView, 5L, "https://two.example", camera);
        require(second.sequence > first.sequence, "new request needs a newer sequence");
        require(!PermissionGate.matches(first, tab, webView, 5L,
                "https://two.example", camera), "old result must not match newer request");
        System.out.println("PermissionGate async-order tests: PASS");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
