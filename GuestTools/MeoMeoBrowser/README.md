# MeoMeo Browser

MeoMeo Browser is a small native Android browser surface for the managed guest.
It uses the Android WebView provider already supplied by the guest image and
keeps the browser chrome in ordinary Android `View` objects.  It does not ship
Chrome, embed a second Chromium runtime, create a JavaScript bridge, or add a
web account layer.

The APK is intentionally independent of AndroidX and can be built with the
Android 36 platform SDK.  The browser compiles the shared
`GuestTools/MeoMeoUI/src` foundation explicitly.  Its surfaces use the shared
continuous-corner drawable and design tokens rather than introducing a second
corner geometry implementation.

## Included behavior

- HTTPS/HTTP address entry with HTTPS Google search fallback for plain text.
- Back, forward, reload/stop, page progress, tab count, six-tab upper bound,
  tab switching, close, and activity state restoration through `WebView`'s
  documented `saveState`/`restoreState` APIs.
- Persistent bookmarks (up to 50), page find, share through Android's chooser,
  and downloads through `DownloadManager` into the public Downloads location.
- Native file selection through the Storage Access Framework.
- Light and dark resource themes, normal Android density and scaled text, wide
  and compact layouts, resizeable activity behavior, and 48dp interactive
  targets.  On a narrow/high-DPI viewport, the address field, tab count, and
  overflow action flow to a second toolbar row so the navigation targets never
  clip the usable address field.  If the width is compact or the usable height
  is below 400dp, the secondary actions row collapses into the overflow menu so
  the WebView still has meaningful vertical space. Toolbar rows grow with the
  configured font scale while keeping each action's 48dp touch target. Below
  320dp usable height, the browser uses one address row and exposes Back,
  Forward, and Reload/Stop as enabled overflow actions, preserving a usable
  page viewport at high DPI.
- Current provider information from `WebView.getCurrentWebViewPackage()`.
- `ACTION_VIEW` handling for HTTP/HTTPS links with a `singleTop` activity, so
  a link sent to an already foreground browser is routed through
  `onNewIntent()` into the current tab instead of opening a duplicate activity.

Hidden tabs pause their individual `WebView` instances while the active tab is
resumed.  The browser never calls the process-wide `WebView.pauseTimers()` API,
so switching tabs does not silently stop timers for another visible surface.
WebView text zoom is derived from Android's current `fontScale` and is bounded
to the implementation's readable 50–300% range.  This bound is a browser
readability guard, not a claim that it replaces every Android accessibility
setting.

## Security and privacy boundary

The manifest disables cleartext traffic.  TLS certificate failures are always
cancelled, Safe Browsing remains enabled, client-certificate requests and HTTP
authentication prompts are cancelled, and unsafe WebView schemes such as
`javascript:`, `file:`, `content:`, and `data:` are not accepted from the
address field.  Unknown `PermissionRequest` resource types are denied.

Camera and microphone requests are considered only for HTTPS (or local
localhost/127.0.0.1 development origins) and still go through Android runtime
permission prompts.  Before the Android prompt, the browser asks for a
separate exact-origin consent; an Android runtime grant from another site does
not silently grant this site.  Geolocation follows the same secure-origin and
per-origin consent rules.  Each pending request is bound to its tab, WebView,
navigation epoch, exact origin, and requested resources.  Runtime permission
dialogs are serialized because Android returns only a request code; a result
that arrives after navigation, tab close, renderer loss, cancellation, or a
newer request is denied and cannot be applied to the newer origin.  These
origin grants are kept only for the current Activity session.  No permission
is silently granted by the browser, and no guest privacy prompt is treated as
a macOS host permission.

HTTP/HTTPS navigations remain inside the WebView.  A `mailto:`, `tel:`, `geo:`,
or `market:` link may open an external handler only when the modern request
callback marks it as a main-frame, user-gesture navigation.  The legacy
callback has no such metadata and therefore denies custom-scheme launches by
default.

The browser does not claim to provide Chromium-level isolation or current
browser-engine features independently of the guest provider.  A provider
failure is surfaced in the provider dialog instead of being replaced by a
network download or a fake page.

## Provider boundary

`WebView.getCurrentWebViewPackage()` is the runtime source of truth.  The QA
image inspected during this implementation reported
`com.android.webview` `134.0.6998.135`, target SDK 35, with both WebView RELRO
objects ready.  That is an environment observation for that image, not a
promise that every image contains that version or that it is the latest
Chromium release.  Updating the provider is an AOSP/image integration task and
is deliberately outside this lightweight browser folder.

## Build

The build is create-only and refuses to write the APK inside the repository:

```sh
GuestTools/MeoMeoBrowser/build.sh \
  --sdk "${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}" \
  --output "$HOME/Library/Developer/MeoMeoPlayer/BrowserValidation/MeoMeoBrowser.apk"
```

It requires the Android 36 platform and build-tools 36.1.0, and it does not
install or launch the result.  The output is signed with a temporary debug
key solely so `apksigner verify` can validate the artifact.

## Source references

The implementation follows the platform contracts documented in:

- [Build web apps in WebView](https://developer.android.com/develop/ui/views/layout/webapps/webview)
- [Manage WebView objects](https://developer.android.com/develop/ui/views/layout/webapps/managing-webview)
- [`WebView` API](https://developer.android.com/reference/android/webkit/WebView)
- [`PermissionRequest` API](https://developer.android.com/reference/android/webkit/PermissionRequest)
- [Android page navigation guidance](https://developer.android.com/develop/ui/views/layout/webapps/webview#navigating)

The globe application icon is the regular Phosphor asset.  The local copy is
kept with its [MIT license](https://github.com/phosphor-icons/core/blob/main/LICENSE).

## Validation boundary

The build verifies Java compilation, resource linking, DEX generation,
alignment, and APK signing.  A running guest is required to validate WebView
provider behavior, page rendering, runtime permission prompts, downloads, and
the actual DPI/resizing matrix; this source-only task does not claim those
runtime checks.
