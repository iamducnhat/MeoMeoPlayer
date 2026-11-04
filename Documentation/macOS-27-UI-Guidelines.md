# macOS 27 UI guidelines for MeoMeoPlayer

**Status:** binding repository guidance for the macOS host UI<br>
**Scope:** `Sources/OrbitApp` and other SwiftUI/AppKit host surfaces<br>
**Target:** macOS 27.0 minimum, Xcode 27 / macOS 27 SDK<br>
**Research fetched:** 2026-10-17 (Asia/Ho_Chi_Minh)

This document turns current Apple guidance and the user's product decisions
into a reviewable implementation contract. It distinguishes three kinds of
statements:

- **Apple guidance** is a recommendation or documented platform behavior from
  Apple's Human Interface Guidelines, developer documentation, or WWDC26.
- **User binding** is an explicit product constraint for this repository. It
  has priority when it narrows or overrides a general Apple recommendation.
- **Project choice** is an engineering decision that makes the binding
  concrete for MeoMeoPlayer. It is evidence about the intended implementation,
  not proof that an unverified runtime path already works.

## Platform contract

The product is a native macOS SwiftUI host around a separate Android guest.
The host targets macOS 27.0 or newer and builds with the macOS 27 SDK. There is
no older-macOS fallback route in this contract. Use APIs because they solve a
documented purpose and are available under the minimum target; do not add an
availability branch solely to support an older release.

The local verification performed on 2026-10-17 found:

```text
Xcode:       27.0 (27A5228h)
SDK path:    /Applications/Xcode-beta.app/Contents/Developer/Platforms/
             MacOSX.platform/Developer/SDKs/MacOSX27.0.sdk
SDK version: 27.0
Package.swift platform: .macOS("27.0")
```

The SDK is the availability check for implementation work. It does not make
an API new to macOS 27. For example, the local SwiftUI interface marks
`ToolbarItemGroup` as available from macOS 11, `NavigationSplitView` and
`GroupedFormStyle` from macOS 13, `fileImporter` from macOS 11,
`ToolbarSpacer` from macOS 26, and `Settings` from macOS 11. These APIs are
valid under the minimum target but must be described as established APIs, not
as macOS 27 additions. The same interface marks `ToolbarOverflowMenu`
unavailable on macOS, so macOS host code should let the system supply its
toolbar overflow instead of adopting that container. WWDC26 session pages
sometimes describe features for the 2027 releases; verify the specific
symbol's availability before adopting or documenting it.

## Decision matrix: purpose → API → source → verification

Every host UI change should be explainable with one row in this matrix. If a
row does not fit, document the reason and the evidence before introducing a
new primitive.

| Purpose | Native implementation | Source and status | Verification evidence |
| --- | --- | --- | --- |
| App/library shell | SwiftUI `Window`/`WindowGroup`, `NavigationSplitView`, `List` selection, `navigationTitle`, `.commands` | Apple guidance: macOS uses spacious resizable windows, a menu bar, and direct access to commands. See [Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/), [Windows](https://developer.apple.com/design/human-interface-guidelines/windows), and [WWDC26 session 289](https://developer.apple.com/videos/play/wwdc2026/289/). | Actual manager screenshot at normal and narrow widths, selected sidebar state, menu command invocation, and keyboard traversal. |
| Top-level navigation | `NavigationSplitView` with a native sidebar and detail column; `List(selection:)` or equivalent native selection | Apple guidance: sidebars are for top-level areas and may be hidden with standard macOS interactions. See [Sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars) and [NavigationSplitView](https://developer.apple.com/documentation/swiftui/navigationsplitview). Project choice: use the split view for the manager/settings hierarchy. | Sidebar shown, hidden, resized, selected with pointer and keyboard; detail updates without a custom navigation bar. |
| Toolbar actions | `.toolbar`, `ToolbarItem`, `ToolbarItemGroup`, native `Button`/`Menu`, and `ToolbarSpacer` when grouping requires it | Apple guidance: keep toolbars deliberate, make commands available in the menu bar, and let macOS move items into its overflow menu. See [Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars) and [WWDC26 session 269](https://developer.apple.com/videos/play/wwdc2026/269/). Project choice: use the local SDK's `ToolbarSpacer` where it improves grouping. `ToolbarItemGroup` and `ToolbarSpacer` are not macOS 27-only APIs. | Screenshot at wide and narrow widths; system overflow is visible when applicable; every toolbar action has a menu/command equivalent; keyboard shortcut works. |
| Settings | `Settings {}`, a native sidebar/pane structure where needed, `Form`, `Section`, `.formStyle(.grouped)` | Apple guidance: app settings belong in the app's Settings item, use panes, keep the settings toolbar stable, and do not spend the main toolbar on a Settings button. See [Settings](https://developer.apple.com/design/human-interface-guidelines/settings). Project choice: grouped forms provide the settings hierarchy. | Open with Command–Comma or the app menu; screenshot of each pane, grouped sections, disabled/error state, and restoration of the last pane. |
| Ordinary actions | SwiftUI `Button`, `Toggle`, `Picker`, `Menu`, `Link`, and their documented built-in styles | Apple guidance: use familiar controls and consistent labels. See [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons) and [Menus](https://developer.apple.com/design/human-interface-guidelines/menus). User binding: no hand-drawn capsules, tracking areas, or custom control button styles for ordinary host controls. | Pointer activation, hover/help where appropriate, Full Keyboard Access, VoiceOver label/value, disabled state, and failure feedback. |
| Contextual actions | `Menu`, `.contextMenu`, command menu, or a native toolbar menu with concise labels | Apple guidance: menus are space-efficient commands; group related items, keep ordering predictable, and use consistent icon treatment within a group. See [Menus](https://developer.apple.com/design/human-interface-guidelines/menus). | Pointer and keyboard opening, correct selection context, disabled/destructive actions, and a menu-bar equivalent for toolbar commands. |
| Transient presentation | SwiftUI `.sheet`, `.popover` where appropriate, `.alert`, `.confirmationDialog`, and native file presentation | Apple guidance: use native presentation and standard dismissal semantics. SwiftUI provides the binding-based presentation APIs in the local SDK. Project choice: use `.fileImporter` for ordinary host file selection; an AppKit file panel is allowed only when required by system integration or an existing file-dialog contract. | Screenshot of the presented and dismissed state, default/cancel keyboard actions, focus return to the invoking control, and failure/cancellation handling. |
| Commands and shortcuts | `Commands`, `CommandGroup`, `CommandMenu`, `.keyboardShortcut`, `FocusedValue`, `@FocusState`, `.focused` | Apple guidance: the menu bar exposes app commands and keyboard-only workflows should work. See [Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/), [Keyboards](https://developer.apple.com/design/human-interface-guidelines/keyboards), [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility), and [WWDC26 session 289](https://developer.apple.com/videos/play/wwdc2026/289/). | Full Keyboard Access enabled; Tab/Shift-Tab order; command menu inspection; shortcut action with the correct focused device/window. |
| Window roles | SwiftUI `Window`/`WindowGroup`, explicit scene IDs, native resizability and state restoration mechanisms | Apple guidance: people resize, move, minimize, and switch among multiple macOS windows. See [Windows](https://developer.apple.com/design/human-interface-guidelines/windows) and [WWDC26 session 289](https://developer.apple.com/videos/play/wwdc2026/289/). User binding: the root app manager and each per-instance app remain separate roles with separate UUID/bundle identity boundaries. | Launch manager and one instance independently; verify separate process/window identity, close/reopen behavior, and the documented quit/stop behavior. |
| Host identity and icons | Existing official Phosphor bold outline controls; authored Icon Composer app/Dock icons | User binding: retain the official bold Phosphor controls and existing filled variants. Back = `caret-left`, Home = `house`, Recent = `stack`. On 2026-10-21, the user replaced the earlier default-app-icon decision with supplied `Player.icon` for the manager and `Device.icon` for instances. Compile the original layers and appearance variants with the macOS 27 toolchain; do not redraw them. | Asset source/hash, actual Finder/Dock screenshots showing both app roles, and semantic labels for host controls. |
| Colors and type | SwiftUI semantic colors (`.primary`, `.secondary`, `.tertiary`, `.quaternary`, `.accentColor`, semantic materials) and system text styles | Apple guidance: dynamic system colors adapt to appearance and contrast; system fonts support legibility and accessibility. See [Color](https://developer.apple.com/design/human-interface-guidelines/color), [Dark Mode](https://developer.apple.com/design/human-interface-guidelines/dark-mode), and [Labels](https://developer.apple.com/design/human-interface-guidelines/labels). User binding: no arbitrary host palette or decorative hard-coded control chrome. | Light, dark, Increase Contrast, Reduce Transparency where applicable, larger text/accessibility settings, and contrast review. Android guest pixels may preserve their own exact canvas palette. |
| Accessibility | Native SwiftUI semantics first; add `.accessibilityLabel`, `.accessibilityValue`, `.accessibilityHint`, traits, focus order, and keyboard actions only when the default semantics are insufficient | Apple guidance: SwiftUI supplies baseline semantics for standard controls and provides accessibility modifiers for custom content. See [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility) and [Accessibility modifiers](https://developer.apple.com/documentation/swiftui/view-accessibility). | VoiceOver labels/values/hints, Full Keyboard Access, visible focus, disabled/error announcements, and actual screenshots of the keyboard-focused and failure states. |
| Android display/input | `NSViewRepresentable`/AppKit only for the Android Metal display surface, native input forwarding, and the minimum bridge needed for that surface | User binding: AppKit is not a second host UI toolkit. Apple’s AppKit modernization guidance favors gesture recognizers and dedicated view APIs over ad hoc tracking loops; see [WWDC26 session 289](https://developer.apple.com/videos/play/wwdc2026/289/). Project choice: `AndroidDisplayView.swift` is the explicit bridge boundary. | Actual running guest frame, pointer/touch/keyboard input, reconnect/failure overlay, and host focus handoff. Do not use guest-canvas screenshots as evidence that host controls are native. |

## Privacy, permission, and recovery links

The Permissions pane is a native settings surface with recovery guidance, not a
permission broker. Preserve the existing behavior and wording when editing
near it:

- Files & Folders and Microphone actions may open a best-effort
  `x-apple.systempreferences:` privacy URL and must retain a visible fallback
  path through **System Settings → Privacy & Security** if the deep link fails.
- Login Items uses the documented Service Management entry point to open the
  Login Items pane. The user makes the final choice in System Settings.
- Recovery hints may classify a host file or microphone denial and offer the
  relevant link plus a retry action. They must not imply that the app can grant
  access, list every privacy decision, or repair a guest `/proc` denial by
  changing macOS privacy settings.
- Keep the public recovery path discoverable from **MeoMeoPlayer → Settings →
  Permissions** and **Help → Permissions & Access…**. The repository's
  [Settings support record](SettingsSupport.md), [Build and permissions
  notes](Build.md), and [Apple Settings HIG](https://developer.apple.com/design/human-interface-guidelines/settings)
  are the source links for this boundary.

This is a project behavior and evidence boundary. An opened System Settings
pane proves only that a link resolved; it does not prove that the user granted
access or that an Android guest service can read a protected path.

## Native host implementation rules

### Navigation and shell

Use a native `NavigationSplitView` for a sidebar/detail relationship. A
sidebar should contain top-level destinations or collections, use succinct
labels, and retain standard selection, hide/show, resizing, and keyboard
behavior. `List` selection and `navigationTitle` supply the platform semantics.

Do not add `NavigationView`, a custom navigation bar, a row of manually drawn
navigation pills, or a shape whose purpose is to imitate a sidebar or toolbar.
Do not use `ZStack` overlays to create a second navigation chrome around a
native split view. A content card or Android guest canvas may have its own
content treatment; it must not masquerade as host navigation.

### Toolbars, buttons, and menus

Toolbars are for frequent actions that act on the current view or selection.
Use `ToolbarItem` or `ToolbarItemGroup`; use `ToolbarSpacer` for a documented
layout separation. Use a native `Button` for an action and a native `Menu` for
related or less frequent actions. Give each toolbar command a menu-bar command
as well, because a toolbar can be hidden or customized.

Let the system provide toolbar overflow. Do not draw an overflow button, a
capsule around every toolbar item, or a custom hover/tracking system. Built-in
SwiftUI styles such as `.bordered`, `.borderedProminent`, `.borderless`, and
`.plain` may be used when their documented semantics fit; defining a custom
`ButtonStyle` or `PrimitiveButtonStyle` for ordinary host controls is outside
this contract.

Use labels that describe actions and states. Icon-only controls need a
meaningful accessibility label and a help string where a tooltip is useful.
Keep destructive actions in the platform's destructive role and use a native
confirmation dialog for consequential actions.

### Settings and forms

Put app-level settings in the SwiftUI `Settings` scene and expose the standard
Settings menu command. Use a stable native pane/sidebar structure and grouped
forms:

```swift
Settings {
    NavigationSplitView {
        List(selection: $selectedPane) { /* panes */ }
    } detail: {
        Form {
            Section("General") { /* controls */ }
        }
        .formStyle(.grouped)
    }
}
```

The snippet is a shape of the decision, not a demand to copy its layout into
every settings view. Keep the current product's pane names, fields, and
behavior unless a request changes them. Do not put a redundant Settings button
in the main window toolbar when the standard App menu command serves the
purpose.

### Sheets, alerts, panels, and commands

Use SwiftUI's state-bound `.sheet`, `.popover`, `.alert`, and
`.confirmationDialog` for normal host presentation. Prefer `.fileImporter` and
the matching native save/export API for file selection. `NSOpenPanel` or
`NSSavePanel` is permitted only for a necessary system integration/file-dialog
path that cannot use the SwiftUI presentation contract; explain the reason in
the change description.

Use `.commands`, `CommandGroup`, and `CommandMenu` for app and device actions.
Use `@FocusState`, `.focused`, `FocusedValue`, and `.keyboardShortcut` to keep
keyboard behavior tied to the current scene and selected device. A custom
global event monitor or tracking loop is not a substitute for a command,
focus, or gesture API.

### Semantic appearance and accessibility

Use semantic colors and system text styles. Keep color as a supplement to a
label, glyph, selection treatment, or status text; color alone must not carry
the meaning of an action or error. Supply light/dark and increased-contrast
assets when a custom asset is truly required. The Android guest display is an
intentional content surface and may retain its guest palette; that exception
does not extend to host buttons, menus, settings, or navigation.

Native SwiftUI controls already carry a large amount of accessibility
information. Add explicit labels/values/hints when an icon-only or composed
view would otherwise be ambiguous. Preserve visible keyboard focus, tab order,
disabled state, and error feedback. Test VoiceOver and Full Keyboard Access
for every changed control group.

## AppKit bridge boundary

The host uses AppKit because the Android display and input boundary is a native
surface. That boundary may contain the `NSViewRepresentable`/`NSView` code
needed to display Metal-backed frames, forward pointer/touch/keyboard input,
and maintain the bridge lifecycle. The boundary may also call a native system
file dialog when the file-dialog contract requires it.

The bridge must not become a hand-built host control library. Do not create
`NSButton`, `NSSegmentedControl`, custom `NSToolbar`, custom sidebar rows,
manual toolbar backgrounds, or AppKit replicas of SwiftUI settings/forms.
Do not use tracking areas to fake hover/selection for ordinary host controls.
The modern AppKit guidance in WWDC26 session 289 is relevant to the guest
surface's input code, but it does not authorize recreating the host UI in
AppKit.


## Android display resize and Metal presentation

The display/input AppKit bridge has a separate resize contract in
[`PlayerLiveResize.md`](PlayerLiveResize.md). Apply that contract when changing
the player window, Android canvas, or Metal presentation path.

The contract keeps four values separate: the complete macOS window frame, the
Android content rectangle, the current Metal drawable size, and Android's guest
display resolution. The default player profile keeps the guest resolution
fixed. Host resizing constrains the Android content rectangle to its aspect
ratio, adds measured native and SwiftUI chrome outside that rectangle, and
updates the Metal viewport. It must not add letterboxing, stretch guest pixels,
or resize Android on every `windowWillResize` proposal.

Use the documented AppKit live-resize lifecycle. `windowWillResize` is the
constraint path; while `inLiveResize` is true, defer non-delegate `setFrame`,
minimum-size, and reconciliation writes. Coalesce one guarded update after
`windowDidEndLiveResize`, retain a stable width/height axis for the drag, and
make each geometry update idempotent. Drop deferred work when the window,
guest dimensions, or generation has changed. Keep filesystem I/O, including
atomic diagnostic replacement, out of resize, drawable, and render callbacks.

Keep drawable size and guest resolution separate. `MTKView`/`CAMetalLayer`
callbacks may update Metal viewport and resource ownership, but they do not
implicitly reconfigure Android. The display path keeps IOSurface/Metal
resources alive until command-buffer completion and avoids CPU pixel copies,
blocking GPU waits, and per-drag guest Surface recreation.

`CAMetalLayer.presentsWithTransaction` is a measured opt-in for composition
that must synchronize with other Core Animation content. Apple documents the
specific sequence as committing the command buffer, synchronously waiting for
scheduling, and then calling the drawable's `present()` method. This project
must not enable it globally or replace the existing presentation call without
before/after presentation evidence. It is an established API available under
the macOS 27 target, not a macOS 27-only API.

The binding source and the unverified runtime boundary are recorded in
[`PlayerLiveResize.md`](PlayerLiveResize.md). The project does not add a
new dynamic guest-resolution setting from this research. Host controls remain
native SwiftUI and continue to use the existing Phosphor icon decision.

**Project engineering decision — orientation size memory.** The AppKit
geometry adapter keeps a bounded, per-player memory of the user-selected
Android canvas width for each quantized logical guest aspect. On a later
orientation or display-size reconciliation, the current
`PlayerWindowGeometryPolicy` recomputes the matching height and host chrome,
then applies the current visible-screen maximum and minimum. The memory is
updated only after a completed live resize, ignores in-progress live-resize
and full-screen callbacks, resets when the player window detaches, and never
stores Metal, IOSurface, or guest frame pixels. This is a project choice for
stable native window behavior; it is not Apple guidance and is not evidence of
runtime acceptance.

The implementation is `PlayerWindowOrientationSizeMemory` in
`Sources/EmulatorCore/PlayerWindowGeometry.swift`, used by the coordinator in
`Sources/OrbitApp/Views/PlayerWindowSizing.swift`. Pure coverage is in
`Tests/EmulatorCoreTests/PlayerWindowGeometryTests.swift` and exercises
orientation round trips, a later user resize winning, same-aspect density
changes, smaller-screen clamping, bounded storage, and detach/reset. The
focused geometry tests and the macOS 27 policy check are source-level gates;
actual landscape → portrait → landscape, live-resize, screen-change, and
full-screen window captures remain a separate runtime QA gate.

## Product boundaries that must remain visible

### Manager and per-instance apps

The root manager controls the library and lifecycle. A per-instance app owns
the player window and its Android session. They are separate app roles with
separate UUID and bundle-identity boundaries. Keep commands and focused device
state scoped to the active role. UI work in another view must not silently
merge the roles or change identity behavior.

### Android guest UI

The Android launcher is documented in
[`MeoMeoHome-UX.md`](MeoMeoHome-UX.md). Its five-column grid, wallpaper-first
canvas, and Home-only favorites dock are guest behavior. The macOS SwiftUI
guidelines do not require the guest canvas to use `NavigationSplitView`,
semantic macOS colors, macOS toolbar controls, or host icon assets. Likewise,
guest UI changes do not justify host restyling.

## Review and evidence checklist

For each host UI change, include the following in the handoff:

1. The affected purpose from the matrix and the chosen native API.
2. The Apple source link and whether the statement is Apple guidance, a user
   binding, or a project choice.
3. The exact host files changed and the explicit Android-guest boundary, if the
   change touches the display/input surface.
4. Actual before/after screenshots of the normal state, a failure/empty state,
   and a keyboard-focus/keyboard-navigation state when controls are involved.
5. The result of `python3 Scripts/check-macos-ui-policy.py` and any runtime
   checks. State clearly what was not verified; source inspection or a local
   static pass does not establish visual, accessibility, runtime, or Apple
   acceptance.

Do not promise that a future macOS release, Apple review, game, store, or
external service will accept an implementation. Report observed evidence and
the remaining uncertainty.

## Official sources and local verification record

The following sources were fetched or inspected on 2026-10-17. They are the
primary references for this guide:

- [What’s new in SwiftUI — WWDC26 session 269](https://developer.apple.com/videos/play/wwdc2026/269/)
  — refreshed SwiftUI appearance, toolbar organization, presentation APIs,
  and document/interaction updates. The local SDK availability record above
  is kept separate from the session's feature overview.
- [Modernize your AppKit app — WWDC26 session 289](https://developer.apple.com/videos/play/wwdc2026/289/)
  — gesture recognizers and dedicated view APIs, keyboard navigation,
  continuity/state restoration, and macOS 27 appearance/concentricity updates.
- [Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/)
  — menu bar, resizable windows, high-precision input, keyboard shortcuts,
  and personalization.
- [Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars)
  — deliberate item selection, system overflow, and menu-bar availability.
- [Sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars)
  — top-level navigation, hierarchy, hide/show behavior, and icon treatment.
- [Settings](https://developer.apple.com/design/human-interface-guidelines/settings)
  — macOS Settings menu, panes, stable toolbar, and avoiding a redundant
  toolbar Settings button.
- [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons)
  — native image/action button behavior, labels, help, and standard sizing.
- [Menus](https://developer.apple.com/design/human-interface-guidelines/menus)
  — command grouping, ordering, and consistent icon treatment.
- [Windows](https://developer.apple.com/design/human-interface-guidelines/windows)
  — primary/auxiliary roles and macOS window behavior.
- [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)
  and [SwiftUI accessibility modifiers](https://developer.apple.com/documentation/swiftui/view-accessibility)
  — multiple input modes, labels, values, hints, and semantic controls.
- [Color](https://developer.apple.com/design/human-interface-guidelines/color)
  and [Labels](https://developer.apple.com/design/human-interface-guidelines/labels)
  — semantic color and system type guidance.
- [Keyboards](https://developer.apple.com/design/human-interface-guidelines/keyboards)
  — Full Keyboard Access and standard shortcut expectations.
- [NavigationSplitView](https://developer.apple.com/documentation/swiftui/navigationsplitview)
  and [Settings](https://developer.apple.com/documentation/swiftui/settings)
  — SwiftUI API references.

The local SDK evidence is intentionally recorded separately from Apple
guidance. On 2026-10-17, Xcode beta 27.0 (27A5228h) resolved to
`/Applications/Xcode-beta.app/Contents/Developer`; `xcrun --sdk macosx
--show-sdk-version` returned `27.0`, and `--show-sdk-path` returned the
`MacOSX27.0.sdk` path above. The SwiftUI interface for that SDK confirmed the
availability declarations listed in the Platform contract. This confirms the
symbols are present in the local SDK; it does not claim they are new, stable,
or visually correct merely because they compile.



## Controls editor window contract — 23 October 2026

The controls editor is a per-device native `WindowGroup`, opened with the
owning instance UUID. The manager routes the request through the existing
nonce-fenced instance channel; it does not own a second live-input editor.
Use `NavigationSplitView` and a native `List` for supported tools, a grouped
`Form` for their information and editable properties, and native toolbar
buttons for Save, Cancel, and Done. The player keyboard toolbar button and
Shift-Command-A open this window.

Placement belongs on the existing Android display. Do not restore the former
snapshot canvas inside the editor window. Palette rows use SwiftUI
`draggable` with `Transferable` data; the live guest overlay uses
`dropDestination`. Scope a payload to both the device UUID and editor session.
Use the aspect-fit guest content rectangle for placement, reject letterbox
coordinates, and persist normalized coordinates. APK file drops remain a
separate operation.

While editing, remove the guest input representable and release its contacts
at dismantling. Continue presenting the existing Metal display. Closing the
editor restores ordinary player input and keeps an unsaved draft in memory;
Cancel discards it. Save validates and atomically persists before publishing
the profile to runtime observers. Do not report a failed write as saved.

Sources: [Apple WindowGroup](https://developer.apple.com/documentation/swiftui/windowgroup),
[Apple draggable](https://developer.apple.com/documentation/swiftui/view/draggable(_:)),
and [BlueStacks controls workflow](https://support.bluestacks.com/hc/en-us/articles/360058928871-How-to-create-and-edit-controls-in-BlueStacks-5).
The BlueStacks reference establishes the palette-to-game interaction; it does
not establish feature parity or Android input correctness in this project.
SDK 27 compilation, profile/geometry tests, actual window captures, and live
guest drag/input checks are separate acceptance gates. Record each result and
its limits rather than treating the policy checker as visual approval.

## Macro presentation contract — 24 October 2026

The Macro Manager is a native SwiftUI sheet whose root is the existing
`NavigationSplitView`. Apple documents `PresentationSizing.fitted` as sizing
the presentation from the content's ideal size and recommends explicit frame
bounds on macOS because fitted presentations remain user-resizable. See
[presentationSizing(_:)](https://developer.apple.com/documentation/swiftui/view/presentationsizing%28_%3A%29)
and [PresentationSizing.fitted](https://developer.apple.com/documentation/swiftui/presentationsizing/fitted).
The local macOS 27 SDK declares this API as available from macOS 15, so it is
an established API available under this product's minimum target, not a
macOS 27-only API.

The project choice is to keep the sheet resizable while giving the split view
a stable native proposal. The historical Host043 choice was
`presentationSizing(.fitted)` followed by
`frame(minWidth: 860, idealWidth: 960, minHeight: 560, idealHeight: 640)`.
The dynamic validation footer remains in a bottom `safeAreaInset` with a
native `Divider` in that historical implementation; the 31 October correction
below supersedes these sizing/footer choices. Parser, controls and player
geometry stay outside this
presentation contract.

The evidence boundary is explicit. Host042's footer-only change failed: an
invalid macro moved both the sidebar Library header and the detail header
above the sheet while the footer remained visible. Host043's presentation
sizing candidate was then observed with the complete sidebar and editor
header visible, the validation error and Done action visible at the bottom,
and Command-S verified in the keyboard-invalid flow. The saved invalid macro
was byte-identical to the expected persisted file. The observed captures are
`host-captures/host043-macro-normal.jpeg` and
`host-captures/host043-macro-invalid-keyboard.jpeg` in the Host036 QA record.
VoiceOver and Full Keyboard Access acceptance for the complete Macro Manager
remain unverified and must be tested before treating this contract as fully
accepted.

### Macro correction candidate — 31 October 2026

Later actual captures of builds 3104 and 3105 reproduced header clipping when
validation added a footer status. Those results supersede any implication
that the historical Host043 check guarantees current behavior. The current
candidate uses the established native `.presentationSizing(.form)` proposal,
a flexible TextEditor, and a footer whose status row always occupies one
caption line. Longer diagnostics remain selectable in a native horizontal
ScrollView and appear in the help text. This is a project choice to stabilize
mutable editor content; actual before/after capture remains required before
accepting it. It does not authorize custom AppKit sheet controls.

Actual 3106 captures of the verified per-instance bundle retained the full
Library/name header, error, footer and Done action. Build 3107 repeated the
normal/empty/error/keyboard checks and exposed the complete diagnostic plus
its Error value in the accessibility tree. The retained local receipt is
`host3107-ui/receipt.json` in the 31 October MuMu improvements QA collection.
These observations accept that reproduced layout defect; VoiceOver and Full
Keyboard Access for the complete sheet remain unverified.

Sources: [FormPresentationSizing](https://developer.apple.com/documentation/swiftui/formpresentationsizing)
and [FittedPresentationSizing](https://developer.apple.com/documentation/swiftui/fittedpresentationsizing).

## Relative pointer input boundary — 31 October 2026

**Project choice:** the Android input surface may use an app-local
`NSEvent` monitor for relative aiming after the user explicitly chooses
Lock Pointer for Aiming. `MouseCaptureCoordinator` owns this narrow input
integration; it does not draw host controls. Use typed `NSEvent.EventType`
and `EventTypeMask` cases rather than numeric event identifiers. The policy
checker permits only the `mouseMoved` token in this helper; tracking areas,
custom hover controls and the other host rules remain checked.

Use the documented Core Graphics cursor-association API and balanced
`NSCursor.hide()`/`unhide()` calls. Release capture on Escape, focus loss,
window closure, stop, editor activation, and geometry or orientation changes.
Keep Command shortcuts available to macOS. A saved profile alone must not
capture the pointer at startup. Report a Core Graphics failure as an actual
error; do not invent a privacy permission or claim to grant one.

The user-facing action belongs in a native SwiftUI menu and the Device menu
bar. Controller and motion-sensor settings likewise use native controls and
grouped forms. The API purpose is guest input integration, separate from
normal host navigation and controls.

Sources: [local event monitors](https://developer.apple.com/documentation/appkit/nsevent/addlocalmonitorforevents(matching:handler:)),
[cursor association](https://developer.apple.com/documentation/coregraphics/cgassociatemouseandmousecursorposition(_:)),
and [NSCursor](https://developer.apple.com/documentation/appkit/nscursor).
These APIs are available under the macOS 27 minimum; this document does not
claim they were introduced in macOS 27. Pure policy tests, SDK compilation,
actual capture/release behavior and guest-delivery evidence are separate
verification gates.
