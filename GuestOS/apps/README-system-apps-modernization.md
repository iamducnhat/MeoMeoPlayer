# Native system-app modernization checkpoint

This product-owned overlay keeps AOSP DeskClock and DocumentsUI as the
functional applications. It changes only resources under the device
package overlay and enables the already-built DocumentsUI Material 3 branch
after the bp4a aconfig value is verified as ENABLED.

The source projects are pinned to:

- DeskClock 862d59edb22a4dba31066ece596e87c1cbfe36d0
- DocumentsUI ca99454776b47322576e6dfb5f00cb778e3b3fd0

apply-system-apps-modernization.py is read-only by default. Its apply mode
stages the allow-listed resource files only. It checks the eight pinned
upstream preimages before staging and refuses a different app revision, a
changed preimage, an unavailable Material 3 build flag, or a non-resource
file.

DeskClock receives semantic day/night colors, API 31+ dynamic system color
aliases, compact-safe dimensions, 48dp tab targets, readable typography,
and a neutral responsive palette. Its native alarm, timer, stopwatch,
world-clock, ringtone, settings, and AlarmClock API components remain
source-owned by AOSP.

DocumentsUI enables the native Material 3 implementation, which supplies
the existing responsive compact layouts, drawer, tabs, picker, search,
roots, dialogs, and file operations. Product resources align its compact
spacing, 48dp controls, semantic dynamic colors, and concentric radius
tokens. The resource-only layer leaves the upstream icon resources intact;
the separate UI-patch provenance records the verified Phosphor Regular
candidate glyphs.

The exact 0.60 smoothing fraction belongs to the shared MeoMeoUI geometry
API. The resource-only overlay keeps native AOSP shape resources where their
state, stroke, inset, or responsive semantics matter. The bounded component
resources described below explicitly use the Java continuous-corner path.

No AOSP source file, app behavior implementation, APK, server checkout, VM,
ADB session, or runtime image is changed by this checkpoint.

## Native continuous component bindings

The shared `GuestTools/MeoMeoUI` Java bytes and one app-local composition
wrapper per consumer are materialized into the pinned DeskClock and
DocumentsUI source projects by the separate
`system-apps-ui-patches.provenance.json` patch. The helper is read-only unless
`--apply` is supplied; it checks each pinned project revision, patch payload,
shared-source hash, wrapper hash, and Phosphor asset hash.

DeskClock keeps its upstream activity root and edge-to-edge rectangular canvas.
The only continuous path binding is the existing AOSP
`@drawable/bg_circle_white` background used by the snooze and dismiss
`ImageView` actions in `res/layout/alarm_activity.xml`. The app-local
`MeoMeoAlarmActionDrawable` resolves the actual `android.R.color.white` and
the density-scaled 28dp radius before creating the shared drawable with a
transparent zero-width stroke. It is bounded by those existing action views,
so it cannot clip the activity root; any later ImageView tint is forwarded by
the wrapper.

DocumentsUI also keeps its upstream `fixed_layout.xml` and `drawer_layout.xml`
roots. The Material 3 inspector bottom sheet uses the existing
`bottom_sheet_dialog_background_m3` resource. Its first layer uses the
app-local `MeoMeoBottomSheetDrawable`, which resolves the active typed
`colorSurfaceContainerLow` theme attribute and
`R.dimen.bottom_sheet_dialog_radius` before creating the shared 0.60 path.
Its second layer restores the native `colorSurfaceContainerLow` fill below
that band so the bottom edge remains square. This preserves the dialog
panel's existing geometry while using the shared corner construction. Other
picker backgrounds and search resources remain AOSP-owned unless they already
have their own resource semantics.

The launcher icon vectors use the pinned Phosphor Regular clock and
folder-simple paths, converted to 108dp adaptive-icon foregrounds with the
shared 72% optical glyph fraction and 8dp minimum inset. The Phosphor MIT
license and exact source hashes remain under `GuestOS/apps/assets/phosphor`.

These are candidate source/resource overlays only. No AOSP checkout, APK,
runtime image, VM, ADB session, build, or visual/accessibility acceptance is
claimed by this checkpoint.
