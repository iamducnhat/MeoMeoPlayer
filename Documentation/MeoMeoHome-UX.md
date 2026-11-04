# MeoMeoHome Android UX

MeoMeoHome is the native Android 16 HOME surface for MeoMeoPlayer. Its visual
reference is Pixel Android 16 QPR1 with Material 3 Expressive: dynamic-color
surfaces, clear typography hierarchy, expressive but restrained motion, and
glanceable controls. The implementation uses the platform Android View toolkit
and PackageManager. It does not use a WebView, AndroidX, a mock launcher, or a
second taskbar.

## Composition

- **Wallpaper first.** The activity reads the active drawable from
  `WallpaperManager`. `WallpaperBackdropDrawable` center-crops it to the
  actual guest display bounds without modifying the source asset. A restrained
  black top/bottom scrim keeps the white Home canvas labels and status icons
  readable over high-contrast photography in both themes. When a restricted
  headless guest cannot expose a wallpaper, the launcher uses a neutral
  dynamic-color fallback.
- **Five-column HOME grid.** The home grid keeps five columns by default, as
  required by the product layout. After real window insets and padding are
  applied, a native TextView measures the localized Settings caption as a
  stable reference shape. The font-aware reference-cell policy keeps five
  columns at normal metrics and permits four or three columns when density,
  font scaling or a narrow viewport leaves insufficient usable width. The
  user explicitly accepted this narrow-workspace exception. The actual
  Home 0.9.23 400dp-wide/font-scale-2 captures use three columns. The 48dp target is
  never reduced; the longest installed application label is never used to
  reflow the whole grid. The grid scrolls when its measured rows exceed the
  space above Search and the dock.
  Labels use native `sp` measurement with `WRAP_CONTENT` and bounded line
  counts; Android's nonlinear accessibility font scaling is allowed to grow a
  row and the grid scrolls rather than applying a hand-written `fontScale`
  multiplier. The accessibility focus ring remains visible. The reference
  cell budget is derived from the available width, spacing, minimum target
  and font-scaled reference geometry; Home 0.9.23 removed the fixed 80dp cap
  that still truncated Settings in the earlier 400dp/font-scale-2 capture.
  Installed labels retain their native rendering and full content descriptions.
  Complete long captions are not guaranteed at 225dp width with 200% text.
- **Home-only favorites dock.** Settings, Files, MeoMeo Root, Play Store, and
  at most one real user app are presented as icon-only favorites at the bottom
  of HOME. The dock is a dynamic-color surface and disappears while the app
  drawer is open or another Android activity is foreground. It is not an
  Android navigation bar or a system taskbar.
- **Functional app drawer.** Tapping the `Search apps` control or swiping up on
  the HOME grid opens one full-height drawer surface. The drawer contains the
  complete filtered PackageManager list, a keyboard-focusable search field, a
  clear action, a close action, and the same adaptive grid. Escape clears a
  query before closing the drawer. Ctrl-K and `/` focus it from a physical
  keyboard. The editor uses the platform no-extract/no-fullscreen IME flags so
  landscape search keeps the drawer and its results visible instead of handing
  the small guest window to an extracted editor surface. The same drawer is
  used for search and app browsing so the launcher does not duplicate
  HOME/search/drawer controls.
- **Interruptible search motion.** Opening the drawer fades the scrim while
  the native panel settles from a 0.985 scale into place. Closing uses the
  matching short fade and scale-down. One generation token cancels the
  previous `ViewPropertyAnimator` and ignores stale completion callbacks, so
  a second tap, Back, or keyboard command can reverse the motion immediately.
  Android's global animation settings disable this motion together with the
  activity transition.
- **Native app actions.** Long-pressing an installed user app keeps `Open` and
  `App info` and adds `Uninstall` only when PackageManager reports a
  non-system, non-managed package. The launcher sends Android's package
  uninstall intent and leaves confirmation, policy errors, and final package
  state to PackageInstaller. It never removes an app silently.
- **Recent-task ownership.** Physical Recent is a host key route (`187`) into
  Android's privileged SystemUI Quickstep `RecentsActivity`. `MeoMeoHome`
  does not synthesize a task list: Android's public recent-task API is
  restricted for ordinary callers, and a fake Home overlay would omit task
  identity, snapshots, and system task policy. The host/SystemUI route is the
  single source of truth; Home owns only its launcher grid and Home-only dock.
- **Insets and rectangular guests.** System-bar and display-cutout insets are
  read from `WindowInsets`. The grid tail is calculated from the actual laid
  out dock/search positions, so density 160/240/320/480, portrait/landscape,
  large font scales, and the IME do not create a fixed overlap. At or below
  360dp of window height, Search uses a compact header above the Home-only
  dock so the first icon and label row remains fully visible. At a large
  accessibility font scale the compact header keeps a 48dp icon-only Search
  target with the native `Search apps` accessibility label; normal text scale
  retains the visible `Search` label. The viewport ends strictly before fixed
  controls; when a window is too short, the Home ScrollView can reveal a
  partial row without drawing it under the dock. Android navigation bars
  remain hidden; physical Back/Home/Recent controls stay with the macOS host
  toolbar. On an exceptionally short 400x225dp guest, the compact Search
  affordance is aligned to the trailing safe edge and the fixed dock reserves
  its own bottom inset, so later grid rows remain reachable by scrolling.

  The Home label becomes one line only below 240dp. At 300dp the first row can
  therefore retain a native two-line label, including at a large accessibility
  scale. The drawer applies the same measured height rule to its chrome: when
  the panel or IME-reduced panel is short, the title header is removed and
  48dp Close/Clear controls stay in the search row while the native grid keeps
  its scroll region.
  On a very narrow portrait window, where two 48dp trailing actions would
  leave no usable text field, Close moves to a title-less 48dp header and Clear
  remains in the search row. Both actions retain native focus and touch targets.
  When the IME leaves an exceptionally short landscape viewport, the drawer
  derives its top margin and padding from the post-IME height, hides the title
  header, and keeps one complete search row above the keyboard.
  Empty results are owned by the visible surface: Home does not show its
  wallpaper message behind the drawer, and drawer feedback uses measured
  `WRAP_CONTENT` height at enlarged font scales.

## Supported logical workspace

The host keeps its physical display ranges (`320...7680` px wide,
`240...4320` px high, and `72...640` DPI), but MeoMeoPlayer also validates the
derived Android logical workspace before saving or preparing a device. Both
logical edges must be at least `225dp`, calculated as `pixels × 160 / DPI`.
This is the smallest edge in the documented compact QA envelope: `1600 × 900`
at `640 DPI` is `400 × 225dp`, and its portrait equivalent is `225 × 400dp`.

The rule is a MeoMeoHome layout support policy, not an Android platform
restriction. Android can boot a smaller logical display, but the native 48dp
touch targets, search/dock controls, and SystemUI surfaces cannot provide a
usable launcher workspace there. The host reports the computed logical size
and asks for a larger resolution or lower DPI; it does not silently clamp the
user's physical configuration. The existing `72 DPI` low-density endpoint
remains valid when its derived logical workspace is large enough.

## Dynamic visual system

The launcher resolves Android's exposed `system_*` dynamic-color resources for
surface, surface container, neutral text, and accent roles, with a neutral
fallback only for images that do not expose those resources. This follows the
AOSP Material You flow: wallpaper/theme source colors feed tonal palettes and
the UI consumes the resulting roles consistently. Light and dark mode both
use the same hierarchy. The supplied wallpaper remains visible rather than
being replaced by an opaque dashboard panel.

Home labels and status-bar icons stay light over the wallpaper canvas, with a
small black scrim/shadow for contrast. The app drawer remains a tonal surface
and uses the resolved light/dark neutral text roles instead of inheriting the
wallpaper label treatment.

All Home-owned rounded surfaces use the shared `GuestTools/MeoMeoUI` contract:
`MeoMeoContinuousCornerDrawable` and `MeoMeoCornerPath` provide the one 0.60
continuous-corner geometry, while `MeoMeoDesignTokens` supplies the spacing,
target, and radius choices. This includes the search affordance, drawer panel,
search row, favorites dock, transient focus/ripple surfaces, settings dialog
background, frosted chrome mask, and legacy icon containers. Android adaptive
icons that already carry a framework mask remain untouched; Home does not
nest a second mask around them.

Home-owned system glyphs use the official Phosphor Regular family: a gear for
Settings, a simple folder for Files, a checked shield for MeoMeo Root, and the
matching magnifier/X pair for launcher search and dismissal. They are packaged
as Android vector drawables. Search and Close/Clear receive the active dynamic
foreground tint at runtime. Settings, Files, and MeoMeo Root use restrained
stable identity containers (blue, amber, and violet respectively) with white
glyphs and a generous optical inset; Search and Close/Clear remain dynamic
monochrome controls. Installed PackageManager artwork remains unchanged for
Play Store and third-party apps. This uses one lighter glyph weight across the
launcher without replacing application branding with a generic icon pack.
Provenance,
license, pinned revision, and source hashes are recorded in
`GuestTools/MeoMeoHome/ASSET-SOURCES.md`.

The Home search pill and favorites dock use translucent tonal surfaces over the
wallpaper. When the guest has a hardware accelerated canvas, the launcher
records the matching wallpaper rectangle once in an Android `RenderNode` and
applies a bounded `RenderEffect` blur behind those two fixed controls. The
recording follows the actual FrameLayout bounds and is rebuilt only when the
window, insets, or wallpaper source changes; it never copies a frame through
CPU memory, blurs the app drawer, or claims Apple's optical refraction. A
software canvas, Android's `disable_window_blurs` setting, power-save mode, or
high-contrast text mode uses an opaque dynamic tonal fallback. The drawer stays
an opaque readable dynamic surface. Native ripples and the existing three
system animation-scale checks remain the interaction feedback; there is no
custom left-slide transition.

Installed package icons are the source of truth. Adaptive icons go directly to
`ImageView`, retaining Android's own adaptive mask and safe zone. A legacy
icon gets one dynamic neutral container and a small inset, clipped through the
same `AdaptiveIconDrawable.getIconMask()` path supplied by the framework
overlay. The launcher no longer uses arbitrary colored Arcticons tiles.
Settings, Files, and MeoMeo Root use the explicitly selected Phosphor Regular
product glyphs with a larger optical inset; Play Store and user apps keep their
installed package artwork. App tiles have no persistent decorative plate:
their wallpaper-first cells retain the native 48dp hit area and expose only a
transient ripple/focus state when interacted with.
The old Arcticons raster resources remain only because the managed guest
packaging/resource-audit contract still carries them for older images; they are
not selected by the current render path. See
`GuestTools/MeoMeoHome/ASSET-SOURCES.md` for provenance.

The source-bounded launch animation uses `ActivityOptions.makeScaleUpAnimation`
when the clicked icon control is attached, visible, and fully inside the
current window. The bounds come from that actual `ImageView` or dock button; a
clipped/recycled child, detached view, or reduced-motion setting falls back to
Android's normal task animation rather than using stale coordinates. HOME's own
API 34+ transition is a short in-place fade and 0.985-to-1.0 scale, so opening
an app does not use a leftward slide. When HOME returns, Android's task/window
transition remains the framework owner; HOME does not claim a cross-package
close animation. A privileged shared-element or remote icon-to-task morph
would require cooperation from SystemUI and the target package and remains
outside this unprivileged HOME APK.

The Home control checklist is backed by platform behavior:

- tapping an app uses its resolved `MAIN`/`LAUNCHER` intent and the native task
  transition;
- long-pressing an app uses Android's `PopupMenu` for `Open` and `App info`,
  with `Uninstall` only for an eligible user package and Android's own
  `PackageInstaller` confirmation screen;
- the Settings tile opens the native Home settings dialog, whose switch is a
  real Android `Switch` and whose state is persisted in launcher preferences;
- Search is a real `EditText` with the platform IME, clear action, keyboard
  focus, package-label/package-ID filtering, and an empty-result state;
- the system-app visibility choice filters the actual PackageManager inventory;
  it does not invent a second app catalog; and
- Recent is intentionally not reimplemented by Home. The host's physical
  Recent control sends `KEYCODE_APP_SWITCH`, and privileged AOSP Quickstep owns
  the real task switcher.

The source and static contract prove that these routes are wired; they do not
prove live visual acceptance. Final guest QA must exercise each route on the
installed platform-signed image and capture normal, empty/failure, and
keyboard-focus states.

## Wallpaper integration

The default wallpaper source is the user-provided
`jeremy-bishop-rqWoB4LFgmc-unsplash.jpg`. The framework overlay stores one
reviewed `meomeo_default_wallpaper` JPEG and exposes it through values
resource references at `values-nodpi-v4`, `values-sw600dp-nodpi-v13`, and
`values-sw720dp-nodpi-v13`, matching the AOSP resources selected by the
guest's logical workspace. Values references are required because
WallpaperManager opens the selected resource as a raw image stream; an XML
`<bitmap>` wrapper would be decoded as XML rather than as the JPEG payload.
The image builder validates the final
compiled vendor Runtime Resource Overlay
`framework-res__meomeo_arm64__auto_generated_rro_vendor.apk` and retains the
base `framework-res.apk` as separate evidence. The launcher is not allowed to
repair a missing default by writing a wallpaper at runtime. Offline proof
records the static `android` overlay contract; the boot-time `idmap` mapping
still requires runtime QA.

MeoMeoHome reads the active `WallpaperManager` result using the platform-signed
`READ_WALLPAPER_INTERNAL` permission and intentionally does not duplicate or
rewrite the image in its APK. If an older/restricted image still denies the
current-wallpaper read, it falls back to `getBuiltInDrawable()` before using
the neutral surface. The center-crop fallback guarantees that the same source
is displayed correctly if the wallpaper provider reports a portrait intrinsic
size on a landscape guest. Existing user-selected wallpaper remains owned by
WallpaperManager and is never replaced by a launcher or framework update.

## Build and verification

`Scripts/build-home.sh` compiles the Java source with the local Android SDK,
runs D8, links with aapt2, aligns with zipalign, and verifies the signed APK.
It includes every Java source under `GuestTools/MeoMeoUI/src` before compiling
Home, so the shared geometry and motion contract cannot silently disappear
from a Home artifact.
The build remains dependency-light and does not add AndroidX or a runtime
network dependency. Static validation should include the APK resource contract
and signer checks. A source/APK build does not prove live visual behavior;
live QA must exercise HOME, drawer/search, launch, keyboard focus, light/dark
palette, notifications, Play Store, and root while recording before/after
screenshots on the actual guest display.

Primary references:

- <https://blog.google/products-and-platforms/platforms/android/material-3-expressive-android-wearos-launch/>
- <https://source.android.google.cn/docs/core/display/material?hl=en>
- <https://developer.android.com/develop/ui/compose/system/icon_design_adaptive>
- <https://source.android.com/docs/core/display/adaptive-icons>
- <https://developer.android.com/develop/ui/views/layout/edge-to-edge>
- <https://developer.apple.com/design/human-interface-guidelines/motion>
- <https://developer.apple.com/documentation/swiftui/adding-a-search-interface-to-your-app>
