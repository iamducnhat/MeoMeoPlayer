# Android 16 system UI implementation

## Visual and platform contract

The original Pixel Android 16 QPR1 / Material 3 Expressive brief has been
expanded by the user's 21 October direction to include iOS 26/27 and current
Huawei design research, with Phosphor system icons. The cohesive guest design
contract is now [GuestVisualDesign.md](GuestVisualDesign.md). The
product remains on its pinned `android-16.0.0_r4` platform (BP4A.251205.006,
QPR2). A visual target does not require downgrading the platform or copying a
Pixel-private APK into a different framework build.

References:

- [Google's Material 3 Expressive introduction](https://blog.google/products-and-platforms/platforms/android/material-3-expressive-android-wearos-launch/)
- [QPR1 walkthrough supplied by the user](https://www.youtube.com/watch?v=sMLBdtmTd1Q)
- [QPR1 screenshot gallery](https://www.droid-life.com/2025/05/20/lets-look-at-android-16-qpr1-and-all-this-material-3-expressive-design/)
- [AOSP dynamic color](https://source.android.google.cn/docs/core/display/material?hl=en)
- [Android nonlinear font scaling](https://developer.android.com/about/versions/14/features#non-linear-font-scaling)
- [Accessible text sizing](https://support.google.com/accessibility/android/answer/12159181?hl=en)
- [Adaptive layout guidance](https://developer.android.com/develop/adaptive-apps/guides/adaptive-dos-and-donts)

## Inspection findings

The running product uses MeoMeoHome for HOME, AOSP Launcher3/Quickstep for the
recents provider, AOSP SystemUI, and the product's Java RootManager. Settings
and the platform dynamic-color infrastructure already exist. The previous
launcher used product-specific icon replacements and overlapping absolute
Home controls. RootManager exposed many non-launchable package/overlay rows
and lacked application search.

The live flag inventory already enabled the new volume panel, volume redesign,
notification shade blur, Compose QS fragment, modern status-bar roots/chips,
icon refresh and bouncer revamp. It did not list Expressive QS tiles or clock
modernization. The matching pinned AOSP source declares both. Product release
values request both names as `READ_ONLY` build values. That makes
`qs_material_expressive_tiles` eligible for the Compose QS path only when
`qs_ui_refactor_compose_fragment` is enabled. The old runtime inventory proves
that prerequisite in the old image, but the rebuilt image still needs an
`aflags` check and rendered QS interaction. The r4 source has no consumer for
`clock_modernization`; the phone status-bar clock remains the legacy
`statusbar.policy.Clock` path until a source integration wires the modern
clock.

Density changes alter the logical viewport. At 1600 x 900 pixels, 480 DPI is
about 533 x 300 dp and 640 DPI is 400 x 225 dp. A fixed-height dock, search
control and unconstrained grid cannot share that height without reflow.
Reducing DPI is not an accessibility repair.

The host therefore keeps the documented physical ranges but rejects a derived
logical workspace whose either edge is below 225dp (`pixels × 160 / DPI`). This
matches the smallest supported compact envelope above, while still accepting
the 72 DPI endpoint when its logical size is large. The check is a MeoMeoHome
layout support policy rather than an Android platform limitation; the host
reports the computed logical size instead of silently clamping resolution or
DPI.

## Shared decisions

| Purpose | Implementation rule | Verification |
| --- | --- | --- |
| Color | AOSP Monet/system tonal roles, theme-dependent on-surface/accent colors | Check light/dark and wallpaper changes; no independent brand palette over SystemUI |
| Typography | Native `sp`, content-measured text, native font scaling | Font size 200%; do not multiply geometry by `Configuration.fontScale` |
| Interaction size | At least 48 dp for product controls and overlaid SystemUI targets | Bounds plus actual keyboard/touch interactions |
| Density | Use logical available window bounds and insets | Low/default/high DPI and portrait/landscape |
| Home | Five columns where they fit, bounded scroll viewport above Home-only controls | No icon/label painting under Search or dock |
| Search | Functional app drawer with real PackageManager results, keyboard focus and empty state | Search, clear, no-match, keyboard, IME |
| Icons | Phosphor product system glyphs, one rounded-rectangle framework mask, installed third-party artwork | Store, Root, Settings, Files and an installed third-party app |
| Motion | Platform transitions; respect animator, transition and window animation scales | All three scales set to zero; no forced drawer animation |
| Navigation | macOS host owns physical Back/Home/Recent; Home alone owns favorites | No guest navigation bar or taskbar over applications |
| Root | Authenticated daemon consent and native dialog, not a launcher preference | Boot without opening Root; allow once, always, deny, timeout, disconnect |

SystemUI's own typography, shapes, media/notification layout, lock-screen
architecture and dynamic-color resources remain implemented by the matching
AOSP code. Product changes are under `GuestOS/systemui` and the device overlay.
Do not invent resource values for a screenshot: confirm each resource and flag
exists in the pinned source before building it.

The supplied wallpaper is the user-provided
`jeremy-bishop-rqWoB4LFgmc-unsplash.jpg`. The product overlay keeps that JPEG
as one reviewed `meomeo_default_wallpaper` payload and exposes it through
values resource references at the three AOSP framework qualifiers:
`values-nodpi-v4`, `values-sw600dp-nodpi-v13`, and
`values-sw720dp-nodpi-v13`. The qualifiers are required because Android's
large-screen framework resource can otherwise win over an unqualified device
overlay. This product enforces device overlays as a generated vendor Runtime
Resource Overlay, so the base `framework-res.apk` remains separate evidence;
the compiled owner is
`vendor/overlay/framework-res__meomeo_arm64__auto_generated_rro_vendor.apk`.
The guest build validates the RRO payload, its `android` static overlay
contract, all three `TYPE_REFERENCE` entries resolving to the single JPEG
source and the single JPEG payload before export. In the offline `idmap2`
probe, a reference is represented as a typed numeric resource ID rather than
as a file path; the proof binds that ID's type/entry portion to the compiled
RRO JPEG resource and records the corresponding payload path. Runtime `idmap`
creation is a boot-time OverlayManager operation and is recorded as pending
until boot QA observes the mapping. The offline proof does not claim that
`WallpaperManager`/BitmapFactory decoded the image at runtime.

The managed-system packager also copies the resulting
`meomeoplayer-wallpaper-resources.json` into
`provenance/guest/` and binds its SHA-256 to the raw guest provenance. This
proof is required when the newer build records the wallpaper fields; older
managed guest lineages without those fields remain readable for migration.

MeoMeoHome reads the active wallpaper through `WallpaperManager` and does not
bundle another large JPEG. Android applies its normal crop for the actual
display. Existing users' wallpaper is not silently replaced merely by
installing a launcher or framework update.

## Verification status

Implementation is in progress. Local Java/APK builds and source validators do
not establish visual or functional acceptance. The full Linux AOSP build,
booted-image checks and screenshot comparison remain required.

The release-value files being present in build staging are build inputs, not
proof that a flag was effective in a booted image or that a surface rendered.
For QS, check both flag values with `aflags` and complete a real open/edit/tile
interaction on the rebuilt image. For the clock, do not report modernization
until the pinned source contains and exercises a consumer on the phone
status-bar path.

The first installed launcher build exposed an initialization-order NPE when
InsetsController was queried before DecorView existed. That startup ordering
was corrected and the platform-signed launcher then cold-launched through ADB.
The subsequent responsive revision also requires rendered checks.

An earlier QS probe produced a guest graphics/input ANR while a screenshot
capture path was involved. A later WindowManager dump reported a visible QS
surface while the native player snapshot still showed Home. These are open
runtime findings. Host GPU remains enabled. Do not call QS visually verified
until a composed-frame comparison and real interaction succeed.

Use a bounded pairwise matrix rather than treating one screenshot as system
acceptance:

- 1600 x 900 at DPI 160, 240, 320, 480 and 640; include the supported 72 DPI
  endpoint for gross layout/resource problems.
- Font scale 1.0, 1.3 and 2.0, including high DPI plus 2.0.
- Portrait and landscape; IME shown/hidden; keyboard navigation and focus.
- Light/dark, RTL, all three animation scales disabled, and configuration
  changes while a search query is active.
- QS and editor, notifications/media, volume, lock/power, permission dialog,
  recents, Root and Store launch. Record unavailable or untested surfaces.

Use `GuestTools/SystemUIProbe` to exercise real Android notifications, media,
permissions and WallpaperManager. It is a temporary test app, not a product
replacement for those services. Remove it from the user's guest after QA.

Host UI remains subject to `macOS-27-UI-Guidelines.md`; guest Java surfaces are
not SwiftUI views. Player icon source is updated from the user-supplied file,
while Device icon source is preserved. Repository publication stays private.

## Live checks recorded on 21 October 2026

The revised host was built, signed and installed, then the primary instance was
started through the manager. A live SurfaceFlinger dump identified ANGLE Metal
on Apple M3 Pro. The managed rectangular-display migration disabled the old
Pixel hardware overlays while preserving the dynamic-color overlays. The new
Home APK was cold-launched and actual player-window screenshots were captured.

At 480 DPI and font scale 1, Home's Search moved into the dock and did not
intersect app labels. The 640 DPI / font scale 2 / portrait run exposed duplicate
empty-state rendering and a narrow Search row. A subsequent installed revision
removed the duplicate state and kept the dock behind the drawer. The measured
label-width and IME matrix still needs completion; these individual observations
are not full accessibility acceptance.

Quick Settings showed its scrim but blank content in the native player even
after a delayed capture. An intervening runtime restart also changed the boot
identity and private ADB port. Both findings remain under investigation. The
full Android build and root-consent boot acceptance are still pending.

Private source was pushed to `iamducnhat/MeoMeoPlayer` on branch
`codex/android16-expressive`; GitHub API visibility and the remote commit were
checked. Runtime data, Google bundles, signing inputs and build outputs were
excluded. Public distribution remains subject to the licensing work in
`OpenSource.md`.
