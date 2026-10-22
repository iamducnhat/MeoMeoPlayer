# Rectangular guest display contract

The MeoMeo guest uses a rectangular display with physical navigation controls
provided by the macOS player. It must not inherit a phone skin's camera
geometry, status-bar height, rounded mask, or camera-protection path.

## Why `pixel_5` caused the 136 px inset

The Android 16 `device/generic/goldfish` phone product includes the Pixel skin
RROs in `product/phone_overlays.mk`. The r4 Pixel 5 framework overlay defines:

```xml
<string name="config_mainBuiltInDisplayCutout">
    M 41,77 a 40,40 0 1 0 80,0 40,40 0 1 0 -80,0 Z @left
</string>
<string name="config_mainBuiltInDisplayCutoutRectApproximation">
    M 0.0,0.0 h 136 v 136 h -136 Z @left
</string>
<dimen name="status_bar_height_portrait">145px</dimen>
<dimen name="quick_qs_offset_height">145px</dimen>
```

Its SystemUI RRO also enables `config_enableDisplayCutoutProtection` and adds
the front-camera protection path. At the observed 480 density this produces
the left `Rect(0,136-0,0)` inset and the oversized status-bar region.

The host emulator's `DeviceSkinOverlay` feature selects these packages from
the AVD `hw.device.name` value. The value is persistent in `config.ini`; it is
not equivalent to the guest's `ro.product.model`. A real-looking model may be
kept for guest identity, while the host skin selector must remain a
non-device-specific value.

## Required host integration

Every newly generated MeoMeo AVD must contain:

```ini
hw.device.name=meomeo_rectangular
skin.path=_no_skin
```

The profile name intentionally does not match any goldfish Pixel skin asset.
Do not use `pixel_5` as the default simply to obtain a model preset. If the
host wants a model preset, map its guest identity separately from
`hw.device.name`.

When adopting an existing AVD, migrate only the selector line in the AVD's
`config.ini`:

```text
hw.device.name=pixel_5  ->  hw.device.name=meomeo_rectangular
```

Preserve the userdata and system images. The migration should run before the
next boot, be idempotent, and cover only a known Pixel selector; it must not
rewrite arbitrary user configuration. A rebuild is not required just to remove
the stale host selector, but a reboot is required for the RRO state to be
recomputed.

### Existing userdata and the overlay feature

Changing `hw.device.name` does not remove an overlay package that was enabled
on an earlier boot. In the Android Emulator source used by this product,
`external/qemu/android/android-emu/android/emulation/QemuMiscPipe.cpp`
implements `miscPipeSetAndroidOverlay()` as follows:

1. When `DeviceSkinOverlay` is enabled, it chooses the skin overlay name or
   `hw.device.name`.
2. It enables an exclusive RRO category only when
   `avdInfo_skinHasOverlay(overlayName)` is true.
3. For an unknown name such as `meomeo_rectangular`, it skips that enable path;
   it does not disable an already enabled Pixel RRO.

This means an existing AVD needs a bounded, one-time migration after the
selector is changed. First inspect the managed guest's overlay list and then
disable only the exact stale packages that are present. For the Pixel 5 state
observed in this project, the migration is:

```sh
adb shell cmd overlay list
adb shell cmd overlay disable --user 0 com.android.internal.emulation.pixel_5
adb shell cmd overlay disable --user current com.android.internal.emulation.pixel_5
adb shell cmd overlay disable --user 0 com.android.systemui.emulation.pixel_5
adb shell cmd overlay disable --user current com.android.systemui.emulation.pixel_5
```

The launcher should run the disable commands only for packages confirmed in
the managed guest's `cmd overlay list`; it must not blanket-disable unrelated
RROs. The engine's `cmd overlay enable-exclusive` operation uses both the
current user and user 0, so the migration mirrors both scopes. It is safe to
rerun after checking the command result and should complete before the next
guest boot.

For future boots, pass the source-supported emulator feature override
`-feature -DeviceSkinOverlay` to the rectangular managed profile. The feature
option is declared by the emulator command-line parser and
`FeatureControlImpl`, and `DeviceSkinOverlay` is a generated host feature.
This prevents the engine from trying to select a phone skin for this profile;
it does not replace the one-time stale-RRO migration above. Keep this override
scoped to the MeoMeo rectangular profile rather than changing the global
advanced-features defaults.

## Physical navigation mode

The framework overlay sets `config_navBarInteractionMode=0`, which is the AOSP
three-button interaction mode, while `config_showNavigationBar=false` keeps
the guest software bar out of the rectangular display. The product property
`qemu.hw.mainkeys=1` completes the host-controlled physical-key contract. The
macOS player sends Back, Home, and Recent; a guest edge swipe must not be the
fallback because it can intercept a bottom-edge touch while no bar is visible.

Managed startup checks those effective values with `cmd overlay lookup` and
`getprop`, then parses `cmd overlay list` before changing an existing user's
state. If the mode is non-zero, it enables the exact AOSP overlay package
`com.android.internal.systemui.navbar.threebutton` with
`cmd overlay enable-exclusive --category` for that user and verifies that the
effective mode returns to `0`. If that package is absent, startup stops with a
build-image error rather than guessing a package name. The package and command
syntax are defined by the pinned AOSP
[`NavigationBarMode3ButtonOverlay` manifest](https://android.googlesource.com/platform/frameworks/base/+/android-16.0.0_r4/packages/overlays/NavigationBarMode3ButtonOverlay/AndroidManifest.xml)
and [`OverlayManagerShellCommand`](https://android.googlesource.com/platform/frameworks/base/+/android-16.0.0_r4/services/core/java/com/android/server/om/OverlayManagerShellCommand.java).

## Product fallback

`res/values/rectangular_display.xml` is a static SystemUI fallback. It clears
the exact r4 camera-protection resources and disables the protection renderer.
It does not replace the framework's display-cutout resource, because that
resource belongs to the parent-owned `frameworks/base/core/res` overlay and
must be cleared there as well if a stale framework RRO is found. Use these
source-proven r4 values in that overlay:

```xml
<string name="config_mainBuiltInDisplayCutout" translatable="false"></string>
<string name="config_mainBuiltInDisplayCutoutRectApproximation"
        translatable="false">@string/config_mainBuiltInDisplayCutout</string>
<bool name="config_fillMainBuiltInDisplayCutout">false</bool>
<bool name="config_maskMainBuiltInDisplayCutout">false</bool>
```

The static fallback cannot reliably defeat a higher-priority runtime Pixel RRO.
Changing the host selector is therefore mandatory; do not treat a smaller
status-bar dimension or the SystemUI fallback alone as a fix.

The source references used for this contract are:

- `device/generic/goldfish/product/phone_overlays.mk` at the Android 16 r4
  tag, which packages the Pixel skin RROs;
- `device/generic/goldfish/phone/overlay/frameworks/base/packages/overlays/pixel_5/AndroidOverlay/res/values/config.xml`, which defines the framework cutout;
- `device/generic/goldfish/phone/overlay/frameworks/base/packages/overlays/pixel_5/SystemUIOverlay/res/values/config.xml`, which enables the SystemUI camera-protection path; and
- `frameworks/base/core/res/res/values/config.xml` plus
  `frameworks/base/packages/SystemUI/res/values/config.xml`, which define the
  empty/default resource contracts used by the product overlay.

These files are in the official
[`android-16.0.0_r4` goldfish tree](https://android.googlesource.com/platform/device/generic/goldfish/+/android-16.0.0_r4/)
and [frameworks/base tree](https://android.googlesource.com/platform/frameworks/base/+/android-16.0.0_r4/).

## Verification boundary

`validate-rectangular-profile.py` checks the resource names and values against
the pinned AOSP source when `--aosp-root` is supplied. It is a source-contract
check. It does not claim that the host generated an AVD, disabled a runtime
RRO, or booted a new image. Runtime verification must inspect the booted
overlay list and `dumpsys display` after the host selector migration.
