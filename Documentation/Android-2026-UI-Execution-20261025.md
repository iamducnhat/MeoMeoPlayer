# Android UI implementation and acceptance, 25 October 2026

This checkpoint records implementation and observed behavior separately. It
does not promote a host engine or claim that the complete Android image has
passed visual acceptance.

## Product decisions

- Keep the Android display rectangular. Continuous corners belong to icons,
  cards, controls, menus, and panels, rather than an artificial activity frame.
- Use the shared `MeoMeoUI` geometry with smoothing `0.60`. Smoothing is not a
  radius of 60 percent of a component. Each component retains an explicit
  radius; nested surfaces reduce radius by their inset.
- Use Regular Phosphor artwork inside product Android app icons. Keep host
  toolbar icons and the supplied Icon Composer application assets unchanged.
- Keep the user's Android density and font scale. Reflow controls, move
  secondary actions into menus, and allow content to scroll when space is
  constrained. Invisible interactive bounds remain at least 48dp.
- Use native Android task management, PackageInstaller, permissions, text
  input, file picking, and WebView behavior. Preserve root consent semantics.

These decisions follow Apple's guidance on [purposeful and interruptible
motion](https://developer.apple.com/design/human-interface-guidelines/motion),
[search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields),
and [readable materials](https://developer.apple.com/design/human-interface-guidelines/materials),
alongside Android's [adaptive View layout guidance](https://developer.android.com/develop/ui/views/layout/responsive-adaptive-design-with-views).
They do not claim to reproduce Apple's private corner geometry or animation
implementation.

## Observed baseline

The disposable Host075 boot had no browser launcher application, although
`com.android.webview` was installed and ready. Home, RootManager, DeskClock,
DocumentsUI, Settings, and the actual Quickstep Recent Apps surface were
captured from the running guest before changes. The baseline Clock used its
older blue/red treatment. The native file picker did not select its available
Material 3 presentation. Changing Home does not change Quickstep or SystemUI.

The package inventory is a historical snapshot. A source overlay or a package
name in that snapshot is not evidence that the new UI has been rendered.

## Current implementation

| Surface | Implementation | Acceptance boundary |
| --- | --- | --- |
| Shared geometry | Java continuous path, alpha composition, XML inflation, semantic light/dark resources, reduced-motion helpers | Pure geometry/alpha tests and local compilation passed; each consumer still needs rendered QA |
| Browser | Real WebView, address field, tabs, history navigation, bookmarks, downloads, file chooser, per-origin consent, compact toolbar | HTTPS, new tab, incoming web intents, Back, and bookmarks were exercised in Host075; permission race policy has pure tests, not a live camera/microphone acceptance claim |
| Home | Regular app glyphs, shared corner surfaces, native search, application information and uninstall intents, icon-origin launch transition | Normal and high-DPI screenshots captured; the uninstall confirmation and complete keyboard/animation matrix remain acceptance gates |
| RootManager | Grouped permissions list, installed-app search, concise service state, compact hierarchy and correct saved-grant accessibility wording | Final platform-signed APK installed; automatic consent appeared and Allow once completed the owned cross-UID canary with clean probe cleanup |
| Clock and Files | Dynamic semantic resource overlays, native Material 3 Files mode, component-scoped continuous drawables, Regular app glyphs | Source and resource compilation evidence only until the combined image is built and booted |
| SystemUI | Scoped continuous notification, QS, volume and media surfaces | Pinned source patch, zero-fuzz and postimage checks; combined AOSP build and rendered acceptance pending |
| Recent Apps | Actual Quickstep card/thumbnail/menu paths and compact action layouts | Pinned source patch and idempotence checks; real task switching, dismissal, snapshots, and animation acceptance pending |

The WebView provider observed in Host075 was `134.0.6998.135`. The new browser
does not update Chromium independently. Provider currency and an update path
remain a distribution requirement; this checkpoint does not describe that
provider as current or production-ready.

The final local RootManager APK has SHA-256
`10d2894e3d31418d5fe71ec767bc0b16009e4c8a411b09cb99b7bf930cbf3582`.
Its consent result proves the bounded owned QA target and ordinary app-facing
`su` flow. It does not establish arbitrary third-party or game memory access.

## Adaptive QA

Captured configurations include 1600×900 at density 320, 400×225dp at density
640 with font scale 2, and a physically rotated 225×400dp viewport at density
640 with font scale 2. The density, rotation policy, and font scale were
restored after each bounded run.

Negative observations were retained. The first short-height Root layout still
spent the viewport on its heading and service prose. A later version moved
search and overflow into one row, put the access switch alongside the compact
heading, and let the permissions list scroll. The first browser toolbar also
used too much vertical space; its short-height mode now retains one address
row and moves navigation actions into overflow.

A swipe beginning inside the fixed Home dock did not test the grid's scroll
viewport. It must not be reported as either a grid scrolling pass or failure.
Likewise, accessibility bounds alone do not prove that every visible pixel is
unclipped. Captures must be compared with the actual rendered image.

UiAutomator can return a previous activity's hierarchy during navigation.
The parent QA helper now retains each attempt and retries a bounded number
of times until the expected package is present. A package-matched hierarchy
still needs visual comparison; it is not a substitute for an actual image.

## Trackpad investigation

The host accumulator now preserves independent fractional axes and handles
finger/momentum lifecycle. Four real Swift tests passed. This is not an
end-to-end scrolling acceptance result.

The active guest input inventory had no pointer device or `REL_WHEEL` /
`REL_HWHEEL` capability. The image enabled `VirtioInput` but omitted the
guest-side mouse/tablet feature keys. The engine ANDs host and guest feature
defaults, so the host defaults alone did not create a wheel-capable device.
Simply enabling the mouse branch would suppress the engine's existing
multitouch device creation. The next boot must demonstrate pointer and
multitouch coexistence, then verify real host scroll, tap, swipe, and pinch.

## Remaining acceptance

Build and boot the combined source snapshot; verify the current Root APK,
Store, browser intent resolution, hidden system apps, light/dark dynamic
color, keyboard navigation, empty/error states, actual Recent Apps actions,
and application uninstall. Capture the host player with a live native display
transport and exercise trackpad input through that window. The older Host075
host window was black while occluded and ADB guest screenshots remained valid.
Raising its actual window restored the current Home image. The black captures
therefore do not establish an engine crash or a persistent display failure.
The raised-window capture is host rendering evidence for that older gRPC boot,
not acceptance of the next native IOSurface/input configuration.

Keep source-only, APK compilation, booted guest rendering, host presentation,
functional interaction, and long-running performance results distinct in the
final handoff.
