#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
browser_dir="$(cd "$script_dir/.." && pwd)"
python3 - "$browser_dir" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
source = (root / "src/dev/meomeoplayer/browser/MainActivity.java").read_text()
manifest = (root / "AndroidManifest.xml").read_text()
build = (root / "build.sh").read_text()

required_source = {
    "shared continuous drawable": "MeoMeoContinuousCornerDrawable",
    "shared design tokens": "MeoMeoDesignTokens",
    "shared density helper": "MeoMeoDensity",
    "Safe Browsing": "setSafeBrowsingEnabled(true)",
    "TLS rejection": "handler.cancel()",
    "unknown WebView resource rejection": "request.deny()",
    "provider reporting": "WebView.getCurrentWebViewPackage()",
    "state save": "saveState(tabState)",
    "state restore": "restoreState(tabState)",
    "download manager": "DownloadManager.Request",
    "file picker": "onShowFileChooser",
    "content access disabled": "setAllowContentAccess(false)",
    "narrow toolbar flow": "updateToolbarLayout()",
    "height-aware action collapse": "shouldCollapseActions(compact, heightDp)",
    "short-height single address row": "isSingleAddressRow(heightDp)",
    "short-height navigation overflow": "if (Boolean.TRUE.equals(singleRowToolbar))",
    "short-height navigation hidden": "navigationRow.setVisibility(singleRow ? View.GONE : View.VISIBLE)",
    "collapsed actions remain reachable": "Bookmark this page",
    "font scale handling": "setTextZoom(webTextZoom())",
    "hidden tab lifecycle": "activeTab.webView.onResume()",
    "media origin consent": "showMediaConsentDialog",
    "location origin consent": "Allow location access?",
    "incoming link routing": "handleIncomingIntent",
    "single-top routing": "onNewIntent(Intent intent)",
}
for label, needle in required_source.items():
    if needle not in source:
        raise SystemExit(f"missing {label}: {needle}")

for forbidden in ("addJavascriptInterface", "proceed()", "setAllowFileAccess(true)"):
    if forbidden in source:
        raise SystemExit(f"unsafe browser behavior present: {forbidden}")

required_manifest = {
    "cleartext policy": 'android:usesCleartextTraffic="false"',
    "internet permission": "android.permission.INTERNET",
    "resizeable activity": 'android:resizeableActivity="true"',
    "single top activity": 'android:launchMode="singleTop"',
    "view intent": 'android.intent.action.VIEW',
    "browsable intent": 'android.intent.category.BROWSABLE',
    "https intent scheme": 'android:scheme="https"',
    "API 36 build target": "--target-sdk-version 36",
}
for label, needle in required_manifest.items():
    haystack = manifest if label != "API 36 build target" else build
    if needle not in haystack:
        raise SystemExit(f"missing {label}: {needle}")

for required in (
    root / "assets/phosphor/globe-regular.svg",
    root / "assets/phosphor/LICENSE",
    root / "res/drawable/ic_globe_regular.xml",
):
    if not required.is_file() or required.stat().st_size == 0:
        raise SystemExit(f"missing or empty asset: {required}")

print("MeoMeo Browser source policy tests: PASS")
PY

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-browser-tests.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
javac -d "$test_dir" \
  "$browser_dir/src/dev/meomeoplayer/browser/PermissionGate.java" \
  "$browser_dir/src/dev/meomeoplayer/browser/ToolbarLayoutPolicy.java" \
  "$script_dir/PermissionGateTest.java"
java -cp "$test_dir" dev.meomeoplayer.browser.PermissionGateTest

cat > "$test_dir/ToolbarLayoutPolicyTest.java" <<'JAVA'
package dev.meomeoplayer.browser;

/** Pure layout regression checks for high-DPI and short-height guests. */
public final class ToolbarLayoutPolicyTest {
    public static void main(String[] args) {
        require(ToolbarLayoutPolicy.isCompactWidth(225f), "225dp width is compact");
        require(!ToolbarLayoutPolicy.isSingleAddressRow(400f),
                "400dp portrait can keep two navigation rows");
        require(ToolbarLayoutPolicy.isSingleAddressRow(225f),
                "225dp usable height needs one address row");
        require(ToolbarLayoutPolicy.shouldCollapseActions(false, 225f),
                "short wide viewport collapses secondary actions");
        require(ToolbarLayoutPolicy.shouldCollapseActions(true, 400f),
                "narrow viewport collapses secondary actions");
        System.out.println("ToolbarLayoutPolicy tests: PASS");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
JAVA
javac -cp "$test_dir" -d "$test_dir" "$test_dir/ToolbarLayoutPolicyTest.java"
java -cp "$test_dir" dev.meomeoplayer.browser.ToolbarLayoutPolicyTest
