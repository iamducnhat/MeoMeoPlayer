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
