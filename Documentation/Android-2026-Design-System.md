# MeoMeo Android 2026 design system

Status: source-level contract for the native guest UI. The primitives in
`GuestTools/MeoMeoUI` are compiled into each Android guest APK; they do not
change the macOS host control plane, add a runtime service, or replace the
Home and Root lifecycle/identity contracts.

## Shared tokens

The shared rhythm is `4/8/12/16/24dp`, and every actionable control has at
least a `48dp` hit target. `MeoMeoDensity.sp` preserves the user's scaled text
size: text is allowed to wrap and scroll, with no font-scale or line-count
clamp. Existing compact/regular Root token names remain source-compatible;
new surfaces should select from the shared spacing and radius values instead of
inventing one-off dimensions.

`MeoMeoDesignTokens` exposes light and dark semantic surface/container roles,
opaque fallbacks, and deliberately translucent alternatives. Opaque surfaces
remain the fallback for high contrast, software rendering, disabled blur, or
uncertain wallpaper. Translucency is used only when the underlying content is
part of the intended surface; the package does not require gratuitous blur.

## Corner geometry

`MeoMeoCornerGeometry.CONTINUOUS_SMOOTHING` is exactly `0.60`. This is a
smoothing parameter in `[0,1]`, not `60%` of a view's width or height. A radius
is an explicit dp/px value, bounded by the measured rectangle. Independent
corner radii are distributed so adjacent rounding and smoothing extents fit on
every edge. An aligned inner surface uses the parent radius minus its inset,
clamped at zero, so the inner and outer corners remain concentric.

The path implementation follows the published Figma-squircle construction:
straight edge to cubic segment, a measured circular arc, then a cubic segment
back to the next straight edge. For a radius `r` and effective smoothing `s`,
the extent budget starts at `p = (1+s)r`; the arc measure is `90(1-s)` degrees,
and the cubic controls are derived from the arc chord and tangent geometry.
When the measured rectangle cannot fit the requested extent, the default
policy lowers effective smoothing while preserving the explicit radius. The
opt-in preserve-smoothing policy keeps the requested smoothing and bounds the
straight extent. This is a documented deterministic approximation based on
published math, not a claim to reproduce Figma's or Apple's private renderer.
The upstream reference is [phamfoo/figma-squircle](https://github.com/phamfoo/figma-squircle),
whose source publishes `getPathParamsForCorner` and the straight/cubic/arc
construction; its README also disclaims exact Figma output.

`MeoMeoCornerGeometry` contains only the radius distribution and segment
math. `MeoMeoCornerPath` is the Android `Path`/`RectF` adapter, so the math
suite can compile and run without Android framework stubs. The drawable
supports XML inflation through the `(Resources, Theme)` constructor, the
existing `create(fill, radius, stroke, strokeWidth)` factory, custom canvas
clipping through `saveForClip(Canvas)`, and API 36 path outlines through
`Outline.setPath`. A caller using this drawable as a view background should
use `View.setClipToOutline(true)` when child clipping is required. The Android
platform documents `Outline.setPath` and path clipping in the
[Outline reference](https://developer.android.com/reference/android/graphics/Outline.html?authuser=0000).

Apple's public guidance treats concentric corners as a shared-center relation,
not a percentage radius. See [SwiftUI's concentric corner style](https://developer.apple.com/documentation/swiftui/edge/corner/style/concentric),
[UIKit's corner configuration](https://developer.apple.com/documentation/uikit/uicornerconfiguration-c.class),
and the [WWDC25 design-system discussion](https://developer.apple.com/videos/play/wwdc2025/356/?time=0).
The guest implementation uses its explicit Android path contract rather than
claiming access to Apple's host rendering implementation.

## Icons and motion

The app-tile glyph prefers an existing official Phosphor Regular asset, one
visual weight level lighter than the Bold control glyphs. Existing Bold
Phosphor vectors remain unchanged for control actions. `MeoMeoIconMetrics`
only supplies optical sizing and centering; it does not create SVGs, modify
path data, or relabel a Bold asset as Regular when the requested Regular asset
is absent.

`MeoMeoMotion` reads Android's
`Settings.Global.ANIMATOR_DURATION_SCALE`. A zero or near-zero scale returns a
zero transition duration and requires the owning surface to update state
immediately. Other values scale the normal duration. No independent guest
animation preference overrides the platform setting.

## Integration and verification

Home and Root build owners must include every Java source in
`GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/` in their existing `javac` or
Android.bp source list before D8/R8. Keep the package name
`dev.meomeoplayer.ui`, and do not copy just the Drawable: geometry, tokens,
density, motion, and icon metrics are one contract. This folder does not edit
Home/Root build scripts.

The pure parameter suite is
`GuestTools/MeoMeoUI/tests/MeoMeoCornerGeometryTest.java`. Run
`GuestTools/MeoMeoUI/tests/run-tests.sh` with the API 36 `android.jar` to check
zero-radius behavior, symmetry, edge-budget normalization, narrow-radius
smoothing limits, straight/cubic/arc tangent joins, concentric insets, and
icon metrics. The suite is source-level evidence only; an installed Android
image, screenshot review, and accessibility matrix remain integration-owned
runtime gates.
