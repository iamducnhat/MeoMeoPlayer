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

## Phosphor system glyph layer

Static SystemUI controls and the separate media, ringer and system volume
states use the official Phosphor Bold outline vectors.  The source repository,
pinned commit, MIT license, resource mapping and generated-file digests are
recorded in `phosphor/provenance.json`; the native VectorDrawable files live
in the product overlay.  Regeneration is deterministic and does not run as a
network-dependent Android build step:

```sh
python3 GuestOS/systemui/phosphor/generate-vectors.py \
  --output GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages/SystemUI/res/drawable
python3 GuestOS/systemui/phosphor/validate-phosphor.py
```

The layer is intentionally bounded.  Battery/charging, Wi-Fi and mobile
signal strength, notification small icons, privacy indicators and animated QS
drawables remain AOSP-owned because their runtime state, animation or app
identity must remain intact.  The validator rejects those resource names and
checks the exact AOSP r4 drawable contract when `--aosp-root` is supplied.  It
does not claim that an image was compiled or that a booted surface passed
visual QA.

## High-density status-bar accessibility contract

The core overlay sets `status_bar_height_default` to `24sp`.  This is the
resource consumed by AOSP `SystemBarUtils`; it lets the framework window grow
with Android's native nonlinear SP converter while keeping the default
fontScale=1 geometry at 24dp.  With the AOSP r4 converter, 24sp resolves to
36dp at fontScale=2 and the stock 22sp SystemUI icon container resolves to
about 35dp, leaving the status-bar content room to render without clipping.

The product does not replace `status_bar_height_portrait` or
`status_bar_height_landscape`, and it does not resize
`status_bar_icon_size_sp`, `status_bar_system_icons_height`, or the clock.
Those values remain owned by AOSP so density, font scale, night mode, RTL and
configuration changes continue through the platform resource graph.  The
validator is source-only:

```sh
python3 GuestOS/systemui/statusbar/validate-statusbar-accessibility.py \
  --aosp-root /path/to/aosp-android-16
```

It proves the overlay unit and the resolved r4 resource names/values.  It
does not prove that a rebuilt image renders correctly.  Booted-image QA at
high DPI, large font scale, portrait/landscape and configuration changes is
still pending until the Linux build is available and the product ADB
transport is online.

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
