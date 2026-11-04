# MeoMeoHome

MeoMeoHome is the native Android 16 HOME surface used by the managed
MeoMeoPlayer guest. It uses the platform View toolkit and PackageManager; the
launcher does not add a second Android taskbar or a software navigation bar.
Rounded Home surfaces and legacy icon containers use the shared
`dev.meomeoplayer.ui` continuous-corner primitive with the product's 0.60
smoothing token. Framework adaptive icons retain Android's own mask rather
than receiving a nested launcher mask.

Opening an app uses the real launcher control as a bounded scale-up origin when
that control is fully visible. Android's task/window transition remains in
charge of the return animation; Home does not claim a cross-package icon morph.
Long-press actions, App info, and the `PackageInstaller` uninstall confirmation,
Search/IME, and the system-app filter all use the corresponding Android
platform surfaces. Recent is owned by privileged Quickstep through the host's
physical `KEYCODE_APP_SWITCH` action.

## Runtime surface updates

The Home activity keeps the bounded wallpaper material honest while it is
visible:

- `WindowManager.addCrossWindowBlurEnabledListener` tracks platform blur
  capability on Android 12/API 31 and later.
- A lifecycle-scoped receiver tracks `PowerManager.ACTION_POWER_SAVE_MODE_CHANGED`
  and `Intent.ACTION_WALLPAPER_CHANGED`.
- `WallpaperManager.getWallpaperId(FLAG_SYSTEM)` is sampled at creation,
  `onStart()`, and `onResume()`, so a wallpaper changed while Home was in the
  background is detected even though the broadcast receiver was stopped.
- Visual callbacks are gated by the started/active lifecycle state; a queued
  callback cannot rebuild an inactive activity after `onStop()`.
- A lifecycle-scoped `ContentObserver` watches the read-only
  `Settings.Global.disable_window_blurs` switch.
- Android 16's high-contrast text listener updates the tonal fallback without
  rebuilding the launcher. `onResume()` remains the compatibility resample.
- A wallpaper change rebuilds the small Home tree while preserving the query,
  drawer visibility, and Home scroll position. It does not reload wallpaper or
  allocate a frame bitmap on every draw.

The search pill and favorites dock use a cached `RenderNode` display list for
their matching wallpaper rectangles. The path is hardware-only, bounded by a
2,000,000-pixel padded node budget, and never reads a frame back through the
CPU. Software canvas, power-save, disabled platform blur, high contrast, or an
oversized node uses the opaque tonal fallback.

If a RenderNode recording throws, the view records a transient failure and
retries only after a lifecycle/effect/layout refresh. A node that exceeds the
pixel budget remains on the fallback until its dimensions change. This avoids
both a permanent fallback caused by one startup race and a per-frame retry
loop.

## Layout and accessibility

The frosting layer is bound to the physical bounds of its real control with
absolute `Gravity.LEFT`/`leftMargin` coordinates. It intentionally carries no
relative margins, so RTL layout direction cannot reinterpret the blur layer's
position. Search and drawer text use native SP measurement with `WRAP_CONTENT`
and a 48dp minimum where the surrounding control has a bounded height. Grid
labels remain multiline and scrollable at large accessibility font scales.

The current development package is MeoMeoHome 0.9.29, version code
2026103101. While the app drawer is open, the Home grid is made invisible
while retaining its measured bounds and outer scroll position; this keeps
recycled Home tile descendants out of the native accessibility hierarchy.
Dismissal restores the grid and gives the Search pill first refusal for focus.
Long-pressing an installed app tile opens the platform PopupMenu
with `Open` and `App info`; user-installed packages also receive the native
`Uninstall` confirmation action. System, Play Store, Root, and launcher-owned
packages never expose a destructive shortcut. The Settings tile keeps its
Home settings shortcut.
At the compact 400 x 225dp workspace used by the high-density
accessibility matrix, HOME keeps the 48dp tile target. A native TextView
measures the localized Settings caption as a stable reference shape. The
font-aware readable-cell policy derives its cap from the current viewport,
spacing, target size, and native font scale; normal metrics retain the
maximum columns, while a large accessibility scale can move the grid from
five to four or three columns so a single-word label receives a cell wide
enough to remain readable. It never uses the longest installed app name to
reflow the launcher. The app glyph starts
at 40dp inside the tile and shrinks only when the measured compact viewport
and the native, scaled label metrics require it (with a 24dp visual floor). Inside
the tile, the compact flow uses a 2dp grid edge, and the Home-only dock
is 56dp high with a 4dp bottom margin. Search remains a separate
launchpad-style affordance; it is never inserted as a sixth dock item. At
normal text scale the affordance keeps the concise visible `Search` label. In
the compact 400 x 225dp flow at a large accessibility scale, it becomes a 48dp
icon-only target aligned to the trailing safe edge while its accessibility
description remains `Search apps`; the native tooltip supplies the same
purpose for pointer users. Labels retain the user's real SP/font scale, use
the platform font padding, and are measured as two-line TextViews.
Launcher-owned glyphs use the official Phosphor Regular
vectors with an optical inset; installed adaptive package icons remain
Android's own artwork and mask. App cells have no persistent decorative plate:
only the native transient ripple/focus feedback is drawn on interaction. The
built-in Play Store and root tools use compact visual
labels (`Play Store` and `Root`) while their tile content descriptions retain
the full application names.

When the fixed composition cannot fit Search, one complete measured grid row,
and the Home-only dock in the current logical viewport, HOME switches to one
outer vertical ScrollView. That flow contains the Search slot and the
full-height adaptive GridView; the dock is a fixed bottom slot above the
guest's navigation inset. The GridView's own vertical scrolling is disabled in
this mode, so a gesture scrolls the whole Home surface and cannot leave a
half-painted row behind the fixed dock. The scroll content reserves the dock's
height, keeping the final row reachable without overlap. The regular-height
composition keeps its existing fixed controls and protected GridView viewport.
The grid reduces its column count when the stable native reference caption
cannot fit the actual inset-adjusted width, while retaining at least three
48dp target-sized cells whenever that geometry fits. The readable cap is
bounded by the target column geometry rather than a fixed global width; real
labels remain native two-line TextViews and their full names remain in content
descriptions. This is a layout adaptation for the available viewport, not a
forced density or font-scale change. Production installation
still requires the platform certificate belonging to the managed Android image;
the local build script defaults to a developer signature when no platform key
is supplied.

The compact flow uses measured, content-sized slots rather than a fixed search
surface. Its minimum rhythm is a 48dp Search target with 4dp breathing room, a
2dp grid edge around the measured tile row, a 56dp fixed dock with a 4dp bottom
margin, and 4dp content padding. This keeps the normal-font 400 x 225dp case
within the viewport while larger native text metrics expand the same flow and
make only the actual overflow scrollable. The fixed dock stays usable while
the Search and grid content scrolls underneath its reserved bottom area.

The compact Home uses a native GridView inside a dedicated Home ScrollView.
The parent stops the GridView child-interception request at the compact flow,
so the enclosing ScrollView uses the platform's normal touch-slop arbitration
for vertical swipes while GridView retains native app taps and long-press
actions. The compact ScrollView also reserves the platform status-bar safe
area when edge-to-edge reports no top inset, so the measured overflow has a
real scroll range and can reveal the
full dock and every measured row. The compact ScrollView clips to its safe
viewport while scrolling, so the Search surface stays below the status icons.
When the large-font compact Home has four or fewer visible essential apps, it
may keep four columns only when the measured scaled reference caption fits the
four-column cell. The 48dp target is not used as a substitute for label
readability: if the caption needs the wider three-column cell, Home keeps that
readable result and the outer ScrollView exposes the later row above the fixed
dock. No app is hidden to preserve a single row. The product browser uses the
short visual caption `Browser` in this grid while its full `MeoMeo Browser`
package label remains available to filtering/search and the tile content
description used by accessibility and package actions. The ScrollView also
consumes vertical generic pointer motion from a host trackpad or mouse wheel,
preserving that scroll path without adding a visible guest scrollbar.
The drawer also reserves enough short-window
height for one complete measured result row; additional results continue to
use GridView scrolling.

When the app drawer is open, Home's grid is removed from the accessibility
tree and its descendants cannot receive keyboard or DPAD focus. The drawer is
announced as an accessibility pane and receives focus through its native
search field and controls. Closing the drawer restores the saved Home focus
when that view still exists; a visible Search pill or Home grid receives focus
when a configuration rebuild or adapter refresh replaced the old view.

Home navigation follows the platform task model. A new `MAIN` + `HOME` intent
closes the transient app drawer, dismisses its IME, clears the transient query,
and returns the Home surface to its first position. Back dismisses the IME
first, then closes the drawer; Back at the Home root is consumed so the Home
task stays visible instead of exposing the previously used application. API 33
and later use `OnBackInvokedDispatcher`; the legacy activity callback keeps the
same state policy on the package's older runtime floor.

The physical Recent button is also a platform task-model operation. The host
sends `KEYCODE_APP_SWITCH` to the managed Android session and AOSP Quickstep
owns the resulting `RecentsActivity`, task snapshots, and task policy. Home
does not call the restricted public recent-task API or draw a parallel task
switcher, so task identity remains under the privileged SystemUI owner.

### Narrow-screen column policy

The user confirmed on 24 October 2026: keep five columns when the workspace
is wide enough; reduce to three or four on narrow displays rather than
shrinking hit areas below the native accessibility budget. The existing
adaptive column calculation implements this policy. High density and font
scale must still preserve scrolling, readable labels and keyboard access;
column adaptation alone is not accessibility acceptance.

### Home redraw QA diagnostics

The launcher contains a build-time-only counter set for investigating
unexpected traversal or draw activity. The normal build uses the checked-in
`HomeQaBuildConfig.ENABLED = false`; the diagnostic action is inert and does
not emit the QA tag. Build an isolated diagnostic APK with:

```sh
Scripts/build-home.sh --qa-diagnostics --output /tmp/MeoMeoHome-QA.apk
```

The diagnostic APK accepts the explicit, one-shot action
`dev.meomeoplayer.home.action.DUMP_QA_DIAGNOSTICS`. Send it after the Home
surface has settled, wait a bounded interval in the harness, and send it
again. The optional boolean extra
`dev.meomeoplayer.home.extra.RESET_QA_DIAGNOSTICS` resets the in-memory
counters before the dump. The snapshot is emitted once under the
`MeoMeoHome.QA` log tag and includes elapsed monotonic time plus counters for
window insets, global layout passes, frosted-bound synchronization outcomes,
adapter binds, frosted layout/size/dirty events, display-list recording, and
`onDraw` calls for each fixed material.

The counters are observational only. They do not schedule work, invalidate a
view, change a layout parameter, or claim that a draw was caused by a
particular callback. Compare two snapshots with the same foreground state and
use `gfxinfo`/frame evidence separately when attributing a sustained redraw.
