# Phosphor system glyph layer

This directory records the small, source-owned Phosphor port used by the
MeoMeo Android 16 guest.  It is a native Android `VectorDrawable` overlay;
there is no icon font, web view, APK skin, or screenshot replacement.

## Provenance

The source glyphs come from the official [`phosphor-icons/core` repository](https://github.com/phosphor-icons/core)
at commit `2b75f3ad12b420c9504ef05df8d2564a28f8500e`.  The selected files are
the Bold weight under `assets/bold/`, each with a 256 by 256 view box.  The
upstream package is MIT licensed; the license text is retained in
`LICENSE`.

Regenerate the checked-in vectors with:

```sh
python3 GuestOS/systemui/phosphor/generate-vectors.py \
  --output GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages/SystemUI/res/drawable
```

The generator pins the upstream commit and writes a provenance manifest next
to the vectors.  Normal Android builds consume the checked-in vectors and do
not need network access.

## Ownership boundary

The overlay targets static SystemUI controls and the separate volume states:

- settings, QS footer actions, editing controls and common navigation glyphs;
- media, ringer and system volume icons, with normal/low/mute/vibrate states
  retained as separate Android resource names, including the legacy vibrate
  drawable used by the pinned r4 volume dialog;
- a small set of stateful resources only when the state transition remains
  owned by the existing SystemUI caller.

Battery level/charging, Wi‑Fi and mobile signal strength, notification small
icons, privacy indicators and animated QS drawables remain AOSP-owned.  They
carry runtime state, animation or app identity; replacing them with a static
glyph would make the surface look consistent while making the product less
correct and less accessible.

The vectors use the existing SystemUI tint path (`?android:attr/textColorPrimary`)
and do not introduce a private palette.  A caller may still apply its normal
active/inactive or disabled tint.  Shape, tonal surface, animation scale,
night mode and reduced-transparency behavior remain Android-owned.  The
selected AOSP resources that declare `android:autoMirrored="true"` retain that
attribute for RTL; their path data is not manually reversed, which avoids a
double flip when the framework applies layout direction.
