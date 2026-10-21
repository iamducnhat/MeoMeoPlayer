# MeoMeoPlayer SystemUI foundation

This directory contains the product-owned SystemUI changes for the Android
16 guest.  The implementation deliberately uses AOSP SystemUI resources and
release `aconfig` values instead of copying Pixel-private SystemUI code.

## Release flags

The pinned `android-16.0.0_r4` source contains the Material Expressive QS and
modern clock implementations in `frameworks/base/packages/SystemUI`, but the
`bp4a` release value set does not enable those two flags.  The two
`releaseflags/bp4a/com.android.systemui/*_flag_values.textproto` files must be
materialized into the corresponding AOSP directory before `lunch`/Soong
configuration:

```text
build/release/aconfig/bp4a/com.android.systemui/
```

They are source-owned `READ_ONLY` release values.  They are not runtime
`device_config` toggles and they do not change a booted image after build.
The existing `aosp_current -> bp4a` alias then consumes them through the
upstream `aconfig_value_set-platform_build_release-bp4a` module.

The source declarations and descriptions are the official Android 16 r4
files:

- `frameworks/base/packages/SystemUI/aconfig/systemui.aconfig`
- `build/release/aconfig/bp4a/com.android.systemui/Android.bp`

`qs_material_expressive_tiles` depends on the existing
`qs_ui_refactor_compose_fragment` path, which is already enabled by the
pinned product's release values.  `clock_modernization` selects the existing
recommended clock architecture.  No proprietary Pixel implementation is
copied into this tree.

## Resource overlay

`device/meomeo/meomeo_arm64/overlay/frameworks/base/packages/SystemUI` only
overrides AOSP names that exist in the pinned SystemUI resources:

- notification action rows use a 48dp minimum interaction height;
- volume-panel affordances use a 48dp touch target;
- logical widths at or above 360dp use a four-column, two-row QS grid, while
  narrower displays retain the upstream two-column fallback.

Colors, typography, dynamic color, night mode, RTL handling, and animation
tokens remain owned by the AOSP Android 16 SystemUI implementation.  This
keeps the overlay compatible with density/font-scale changes and avoids a
static mock or a hard-coded Pixel-only palette.

## Integration and validation

The guest build script should stage the release value files into the pinned
AOSP checkout before `lunch`; the device overlay is already copied with the
rest of the marked product tree.  The bounded staging helper is:

```sh
python3 GuestOS/systemui/stage-releaseflags.py \
  --aosp-root /path/to/aosp-android-16
```

It copies only files that are absent and refuses a conflicting destination.
Validate the overlay against that checkout with:

```sh
python3 GuestOS/systemui/validate-overlay.py \
  --aosp-root /path/to/aosp-android-16
```

The checker verifies that every overlaid resource and every release flag is
defined by the pinned AOSP source, and that each release value is an enabled
read-only value for `com.android.systemui`.

## Rectangular guest display

The `rectangular-profile/` contract covers a separate emulator integration
detail that resource-only SystemUI work cannot solve. Goldfish's
`DeviceSkinOverlay` host feature selects Pixel RROs from the persistent AVD
`hw.device.name` value. A `pixel_5` selector injects the r4 Pixel 5 framework
cutout (`136px` left bound at the observed density) and the SystemUI camera
protection path before SystemUI starts.

The host must generate and migrate MeoMeo AVDs to
`hw.device.name=meomeo_rectangular`; the guest model identity remains a
separate setting. The checked-in `rectangular_display.xml` is a defensive
SystemUI fallback that clears the exact r4 camera-protection resources. It
cannot reliably override a higher-priority runtime Pixel RRO, so the host
selector migration is mandatory. Validate the fallback with:

```sh
python3 GuestOS/systemui/rectangular-profile/validate-rectangular-profile.py \
  --aosp-root /path/to/aosp-android-16
```
