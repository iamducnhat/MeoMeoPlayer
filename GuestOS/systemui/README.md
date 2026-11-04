# MeoMeoPlayer SystemUI foundation

This directory contains the product-owned SystemUI changes for the Android
16 guest.  The implementation deliberately uses AOSP SystemUI resources and
release `aconfig` values instead of copying Pixel-private SystemUI code.

## Release flags

The pinned `android-16.0.0_r4` source declares the Material Expressive QS and
clock-modernization flags and contains related SystemUI source units.  The
upstream `bp4a` value set does not ship product values for these two names, so
this product owns two
`releaseflags/bp4a/com.android.systemui/*_flag_values.textproto` files.  They
must be materialized into the corresponding AOSP directory before
`lunch`/Soong configuration:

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

`qs_material_expressive_tiles` only changes the tile renderer after
`qs_ui_refactor_compose_fragment` has selected `QSFragmentCompose`; it does not
select the Compose fragment itself.  The recorded `aflags` dump from the old
image showed that prerequisite enabled as a default read-only system flag, but
that is evidence for that image only.  Neither the checked-in product release
directory nor the upstream r4 `bp4a` directory contains a value file for this
prerequisite, so the rebuilt image must be checked before the Expressive QS
renderer is claimed effective.

The r4 `systemui.aconfig` declaration and this product's release value for
`clock_modernization` do not establish a clock change: the pinned r4 SystemUI
source has no consumer of `Flags.clockModernization()` (or an equivalent
`ClockModernization` wrapper).  The standard phone status-bar path still
inflates the legacy `statusbar.policy.Clock` from `status_bar` and uses
`status_bar_clock_size`.  A later source integration is required before this
flag can be described as a clock modernization.  `scene_container` is a
separate Flexiglass architecture and is not a prerequisite for the QS tile
renderer.  No proprietary Pixel implementation is copied into this tree.

After boot, verify the two QS flags and then exercise Quick Settings in the
native player; staging a textproto or changing an ADB runtime value is not
booted-image or rendered proof:

```sh
adb shell aflags list | grep -E \
  'com\\.android\\.systemui\\.(qs_ui_refactor_compose_fragment|qs_material_expressive_tiles)'
```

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

### Short logical-height landscape profile

The rectangular guest can be as small as `400x225dp` when the host selects a
high density.  In Android 16 r4, `values-land/config.xml` enables the
large-screen shade header.  Its `large_screen_shade_header_height` defaults to
`status_bar_height` (24dp), while the header text follows the user's font
scale; the stock allocation enlarges the parent and clips the first tile at
`fontScale=2`.  The overlay has
three landscape height bands:

* `values-land/` (h<300dp, including the actual 400x225dp profile) uses
  fixed `32dp` slots for the non-interactive large-screen and QS parents.  The
  previous `24sp` parent expanded to 144px at 640dpi/fontScale=2 and left only
  180px of the first tile inside the fixed viewport.  `32dp` is the smallest
  reviewed slot that contains the measured 119px date and leaves 196px of
  first-tile exposure.  The date and system-icon content remains `32sp`, so
  the user's font scale is preserved.  It also keeps
  `qs_panel_padding_top` at `4dp`, removing the inherited 8dp resource gap
  before the existing Compose QS scroll viewport.
* `values-h300dp-land/` keeps the 32sp font-scale-aware header and the zero
  non-interactive QS gaps through h300--399dp, while independently restoring
  the regular notification budget.
* `values-h400dp-land/` restores the Android 16 r4 regular landscape header
  gaps, including `qs_panel_padding_top`, once the logical height is at least
  400dp.

The h225 policy follows the actual Android 16 r4 measurement chain.  The
large-screen header helper constrains the split shade header from
`large_screen_shade_header_height`, and the `combined_qs_header` parent uses
`qs_header_height`.  Both compact parent slots are fixed at `32dp` so the
font-scaled child date cannot enlarge the whole header.  `QSFragmentCompose`
then places
`qqsPadding + qs_panel_padding_top` in its single outer `verticalScroll`,
keeps the native 16dp panel separation before brightness, and leaves the
footer as its fixed sibling.  The native brightness container remains a
40dp track with its 6dp vertical frame, and the tile pager retains its 72dp
intrinsic row with a 48dp interaction floor.  Only the non-interactive
header and resource padding are reduced; font scale, density, tile targets,
  footer reachability, and the single outer scroll remain native.  This is
  intended to leave the 400x225dp source budget for one complete 48dp target
  at the initial scroll position while lower tiles remain reachable by the
  same scroll and accessibility actions; actual pixel bounds and reachability
  remain runtime acceptance gates.

The source policy does not claim rendered gesture or visual verification.  A
fresh guest build must check the 640dpi/fontScale=1 and =2 profiles, assert a
complete first interactive target in the initial viewport, and traverse the
remaining tiles and footer through the outer scroll and accessibility actions.
`values-h300dp/` restores the Android 16 r4 portrait spacing.

The notification shade needs a separate compact-height budget.  The host055
NSSL geometry capture at 1600x900, 640dpi, and `fontScale=2` recorded a
384px top padding from the full Compose QS header, a 613px layout height, and
only a 229px stack end height.  With the stock 192px section header and
48dp shelf, all three notification records were retained but placed in the
shelf (`inShelf=true`), so the rendered shade showed shelf icons without a
notification row.  The compact `values-land/` overlay therefore sets
`notification_panel_margin_bottom` to `0dp` and the non-interactive
`notification_section_header_height` to `0dp`, while keeping
`notification_shelf_height` and notification interaction targets at 48dp.
This lets the first row begin in the main stack before the shelf clamp and
leaves the shelf as the overflow state.  The more-specific
`values-h300dp-land/` qualifier explicitly restores the Android 16 r4 values
(`32dp` bottom margin, `48dp` section header, and `48dp` shelf); omitting those
entries would allow the compact `values-land/` values to leak into regular
landscape.  The arithmetic contract does not prove that a full expanded row
fits.  A rebuilt guest and runtime shade/accessibility-scroll capture are
still required before calling the rendered fix verified.

The source contract is checked by:

```sh
python3 GuestOS/systemui/validate-overlay.py --aosp-root /path/to/aosp-android-16
python3 -m unittest Tests/GuestOS/test_systemui_compact_height_policy.py
```

### Compose compact-height patch

The resource contract cannot by itself constrain the Android 16 Compose QS
pager.  On a 400x225dp landscape surface, the weighted scroll viewport can be
shorter than one tile while the native scaled tile label is measured inside a
fixed 72dp expressive tile.
The reviewed r4 source patch at
`patches/android-16.0.0_r4-compact-qs.patch` keeps AOSP's single bounded QS
viewport and its existing vertical scroll owner, clips that viewport, and gives
the paginated tile pager a 72dp minimum row height.  It also changes the r4
`TileContainer` and `LargeStaticTile` fixed `.height(TileHeight)` modifiers to
`.heightIn(min = TileHeight)`: icon-only tiles retain the 72dp minimum, while
large tiles can grow to the measured native label content at an enlarged font
scale.  The footer remains a fixed sibling, and the pager reports its intrinsic
row height to the existing outer scroll so larger content remains reachable by
touch and accessibility scroll actions.  It does not add a second unbounded
scroll or measurement wrapper, clamp `fontScale`, change density, shrink the
48dp interaction target, or select a software renderer.

The patch is applied only by the pinned helper:

```sh
python3 GuestOS/systemui/apply-compact-qs-patch.py \
  --aosp-root /path/to/aosp-android-16 \
  --report /path/to/aosp-android-16/.meomeoplayer-systemui-compact-qs-patch.json
```

The helper requires `frameworks/base` revision
`45034f0663f960d9ee5fb0a101a4732b71f6e2f4`, verifies the patch SHA-256
`75d0344d41f43b8fda0a98fdb4382065a8756c80f8b903a4252bfa0bd89fa8f0`, and
accepts only the recorded before/after SHA-256 values for
`QSFragmentCompose.kt`, `PaginatedGridLayout.kt`, and `infinitegrid/Tile.kt`.
A second invocation
reports `already_applied`.  A shared incremental AOSP checkout that still has
the exact predecessor receipt and predecessor source hashes is migrated in one
bounded step: the helper archives the old receipt byte-for-byte, verifies the
legacy patch hash, runs `git apply --reverse --check -p3` from `frameworks/base`,
and then applies the current patch.  It never resets or checks out unrelated
AOSP files.  Any other source state fails before `patch` runs.  The retained
predecessor patch is
`patches/android-16.0.0_r4-compact-qs-legacy.patch`; the canonical receipt's
`migration` record names the archive and both hashes.
The JSON receipt and
`provenance/android-16.0.0_r4-compact-qs.json` are source-application
evidence.  `runtime_verified` remains false until a Linux image is built and
high-DPI/font-scale UIAutomator and accessibility tests are run.  The
continuous-corner stage consumes the compact QS `Tile.kt` postimage; its
helper and provenance pin that composed preimage and reverse it only with its
zero-fuzz restore API before an earlier helper is rerun.

The receipt declares the producer roles consumed by the guest packager:
`systemui-compact-qs-patch`, `systemui-compact-qs-patch-script`,
`systemui-compact-qs-patch-report`, and
`systemui-compact-qs-patch-report-export`.  The corresponding product export
is `meomeoplayer-systemui-compact-qs-patch.json`; the Android build records
its digest beside the existing guest artifact inventory.

## Continuous-corner surface patch

The bounded continuous-corner patch applies the frozen `GuestTools/MeoMeoUI`
geometry to the actual Android 16 r4 consumers that own notification row
backgrounds and stack clipping, Quick Settings tiles and footer actions, and
the Compose volume/media-output panel.  It stages the two shared Java
geometry adapters into SystemUI and wraps existing Compose shapes.  It does
not clip an activity root, replace a notification or tile view, change touch
targets, clamp font scale, or modify Quickstep/Launcher3.

Apply it only to the pinned `frameworks/base` checkout:

```sh
python3 GuestOS/systemui/apply-continuous-corners-patch.py \
  --aosp-root /path/to/aosp-android-16 \
  --report /path/to/aosp-android-16/.meomeoplayer-systemui-continuous-corners.json
```

The helper requires revision
`45034f0663f960d9ee5fb0a101a4732b71f6e2f4`, verifies patch SHA-256
`5009157ad157694b8ae717e852701c059937b31d0e5f9e898fe49f0cec53fc7f`,
accepts only the recorded before/after hashes, applies with zero fuzz, and
rejects a mixed or unknown source state before mutation.  Its receipt and
`provenance/android-16.0.0_r4-continuous-corners.json` are source provenance;
`runtime_verified` remains false until an AOSP build and actual notification,
Quick Settings, volume, media-output, accessibility, and animation checks are
performed on the guest.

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

The AOSP r4 `SystemBarUtils` contract uses a fixed `24dp`
`status_bar_height_default`.  The product keeps that value and pins the
collapsed status-bar chrome to the same dp geometry.  The earlier `24sp`
override made the entire status-bar window grow with the accessibility font
scale; at the matrix's `640dpi` and `fontScale=2`, the clock and connectivity
glyphs became oversized and were clipped in the 1600x900 guest.

The product RRO fixes the status-bar icon slot, clock, battery, Wi-Fi, mobile
signal and spacing dimensions to their AOSP r4 proportions in dp.  App text,
notification body text, the expanded shade and the user's `fontScale` remain
owned by the platform.  This is a chrome geometry correction; it does not
force `fontScale=1`, change `wm density`, hide the status bar, or replace the
SystemUI implementation.  The derived `status_bar_height_portrait` and
`status_bar_height_landscape` aliases remain AOSP-owned so cutout/inset logic
continues through `SystemBarUtils`.

The validator is source-only:

```sh
python3 GuestOS/systemui/statusbar/validate-statusbar-accessibility.py \
  --aosp-root /path/to/aosp-android-16
```

It proves the overlay unit and the resolved r4 resource names/values.  It
does not prove that a rebuilt image renders correctly.  Booted-image QA at
high DPI, large font scale, portrait/landscape and configuration changes is
still required after the next Linux build.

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

## Compact Quick Settings footer width

The V15 640dpi capture at the supported `400x225dp` landscape profile showed
several transient footer state icons painting into the active-service label.
The captured r4 `FooterActions.kt` measured its weighted label inside an
intrinsic-width `Row`, so the label did not receive the finite width of its
native text button.  The bounded footer patch keeps AOSP's `AnimatedContent`,
content descriptions, `maxLines=1` ellipsis, native action controls and 48dp
button floor, then adds `fillMaxWidth()` to both native text rows so the
weighted label is measured against the parent button.

The compact RRO sets the existing AOSP `qs_footer_padding` to `8dp` only for
`values-land` (the `400x225dp` short profile).  The more-specific
`values-h300dp-land` and `values-h400dp-land` overlays explicitly restore the
native `20dp` value.  The 48dp action size and 60dp footer height remain AOSP
owned.  The existing `overlay_qs_layout_brightness_thumb_height` marker is
retained for the product resource contract; the validator does not claim that
this name is consumed by the AOSP `BrightnessSlider`.

Apply the footer source patch after the existing compact-QS and
continuous-corners patches at the pinned `android-16.0.0_r4` revision:

```sh
python3 GuestOS/systemui/apply-compact-qs-footer-patch.py \
  --aosp-root /path/to/aosp-android-16 \
  --report /path/to/aosp-android-16/.meomeoplayer-systemui-compact-qs-footer.json
```

Validate the patch and resource selection with:

```sh
python3 GuestOS/systemui/validate-compact-qs-footer.py
python3 GuestOS/systemui/validate-compact-qs-footer.py \
  --aosp-root /path/to/aosp-android-16
python3 Tests/GuestOS/test_systemui_compact_qs_footer_patch.py
```

The helper, validator and provenance receipt prove source bytes and layout
contracts only.  `runtime_verified` remains `false` until a fresh guest build
captures the 640dpi profile at normal and enlarged font scale after animation
settling, and verifies footer action reachability and tile accessibility
scroll.
