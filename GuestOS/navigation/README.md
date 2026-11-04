# Quickstep physical-navigation contract

MeoMeo renders Back, Home, and Overview as native macOS player controls. The
guest framework overlay therefore sets `config_showNavigationBar=false`, while
the managed startup policy keeps the effective Android navigation interaction
mode at AOSP mode `0`.

Android 16 Quickstep normally creates a `swipe-up` `InputMonitor` from
`TouchInteractionService.initInputMonitor`. Its existing mode check still
allows that monitor when a trackpad is connected or the assistant gesture is
available in button navigation. That exception is correct for a phone with a
visible software navigation bar, but it lets Quickstep claim the bottom edge
of the MeoMeo rectangular display.

`quickstep-hidden-navigation.patch` adds one product-scoped guard immediately
after `disposeEventHandlers`:

```java
if (!getResources().getBoolean(
        com.android.internal.R.bool.config_showNavigationBar)) {
    return;
}
```

The guard is unconditional for the product's hidden framework navigation bar.
It does not inspect a mutable gesture mode and therefore cannot be bypassed by
a stale gestural overlay or a user selecting a gesture mode in Settings. When
the framework navigation bar is visible, the pinned AOSP mode, assistant, and
trackpad logic remains unchanged.

The guard only controls creation of Quickstep's swipe-up input monitor.
TouchInteractionService's existing Overview IPC and key-driven Recents paths
remain available; this patch does not change `mInputConsumer`, overview
commands, or application scrolling.

## Home activity system-bar handoff

`GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java` keeps the
status bar available over the launcher wallpaper and requests only the
navigation-bar inset to be hidden through the Android 16
`WindowInsetsController`. It deliberately does not set
`BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE`, `SYSTEM_UI_FLAG_IMMERSIVE_STICKY`, or
`SYSTEM_UI_FLAG_HIDE_NAVIGATION`: those app-level immersive options are
documented to allow hidden bars to reappear through user interaction or an
edge swipe. The legacy `setSystemUiVisibility` call contains layout flags only
so a decor replacement cannot change the launcher's edge-to-edge geometry.

The product overlay and managed startup policy remain the authority for the
absence of an Android navigation surface:
`config_showNavigationBar=false`, interaction mode `0`, and
`qemu.hw.mainkeys=1`. The Home activity change therefore does not replace or
weaken the explicit host Back/Home/Recent controls. It also leaves Home's own
app-grid fling, search, dock, and ordinary scrolling behavior intact; those
are application gestures rather than system navigation.

The Android documentation describes `BEHAVIOR_DEFAULT` as still allowing
hidden bars to be revealed with system gestures, while
`BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE` explicitly reveals transient bars.
Because this managed product has no software navigation surface, Home leaves
the behavior unset and relies on the product navigation policy instead of
selecting either reveal behavior. A built guest runtime test must still verify
that WindowManager has no navigation-bar window and that bottom/side swipes do
not change the foreground task; this source change alone is not runtime proof.

## Optional runtime check

The existing native SystemUI surface runner exposes a bounded acceptance gate
for that runtime proof:

```bash
Scripts/run-guest-systemui-surface-qa.py run \
  --session /path/to/session.json \
  --artifact-receipt /path/to/SystemUIProbe-artifact.json \
  --output /path/to/empty-output \
  --check-physical-navigation
```

The flag is opt-in; the normal SystemUI campaign is unchanged. For each
selected density/font profile, the runner launches the owned
`SystemUIProbe` MainActivity, derives bottom, left, and right edge swipes from
fresh inset-safe UiAutomator geometry, and refuses to dispatch a gesture when
every candidate lane intersects a semantic probe node. Each gesture stores the
pre/post `topResumedActivity`, full WindowManager dump (including any
`NAVIGATION_BAR_PANEL` window), UiAutomator XML, and PNG in the run output. A
successful edge case requires the probe ActivityRecord and UID to remain the
same, no visible/ready navigation-bar window to be present, and the probe's
semantic geometry to remain unchanged.

The same opt-in run records separate `KEYCODE_HOME`, `KEYCODE_APP_SWITCH`, and
`KEYCODE_BACK` transitions with their own before/after evidence. The ADB
swipes and key events validate the guest input path only; a physical
trackpad gesture is explicitly reported as **unverified** and cannot be
claimed from this runner.

References:

- <https://developer.android.com/reference/android/view/WindowInsetsController>
- <https://developer.android.com/reference/android/view/View#SYSTEM_UI_FLAG_IMMERSIVE_STICKY>
- <https://developer.android.com/develop/ui/views/layout/immersive>

## Build integration

`apply-quickstep-hidden-navigation.py` runs after the pinned repo sync and
before any Ninja target. It verifies:

- Launcher3 peeled project commit `bbd0e27be08cf2f957b62f5af95669b3203b92a0`; the annotated r4 tag object is `d4462e983b65f0eed7c570b70b2ce172bfc8ad7e`;
- the exact Android 16 r4 `TouchInteractionService.java` blob;
- the reviewed patch SHA-256 and before/after source hashes;
- a clean `--fuzz=0` dry-run before applying the patch;
- the final source hash after applying.

The helper is idempotent and writes a JSON receipt in the AOSP checkout. The
guest build exports that receipt next to the image artifacts and includes the
patch/helper/report hashes in `meomeoplayer-source.sha256` and
`meomeoplayer-provenance.txt`.

The helper and source tests are static/source-contract checks. They do not
claim that a built image compiled the internal resource reference or that
Quickstep runtime input behavior has been verified. The build's Launcher3
module is declared with `platform_apis: true`; the first full AOSP build is
the compile acceptance gate for `com.android.internal.R.bool.config_showNavigationBar`.
