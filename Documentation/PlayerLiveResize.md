# Player live resize and Metal presentation contract

**Status:** binding engineering guidance for the macOS player display surface
**Target:** macOS 27.0 or newer, built with the macOS 27 SDK
**Evidence date:** 2026-10-22 (Asia/Ho_Chi_Minh)

This document records the resize policy for the macOS player around the
Android guest canvas. It separates source findings, Apple-documented behavior,
project decisions, and runtime evidence. A source finding describes what the
inspected code contains; it does not prove that the current MeoMeo binary
behaves that way.

## The three sizes that must stay separate

The player has three independent geometry layers:

1. **Window geometry** is the complete macOS window, including the title bar,
   toolbar, status strip, error banner, and the screen's usable bounds.
2. **Android content geometry** is the rectangular guest canvas. Its aspect
   ratio is the Android display ratio, and its edges must meet the display
   region without letterboxing.
3. **Metal drawable geometry** is the current drawable size supplied by
   `MTKView` or `CAMetalLayer`. It follows the host content viewport and is a
   presentation resource, not an instruction to change Android's display.

A fourth value, **guest display resolution**, belongs to Android/SurfaceFlinger
or to a guest display agent. The default MeoMeo profile keeps this value fixed
while the host window is resized. Host scaling changes the viewport and
presentation geometry; it does not recreate the Android surface.

The outer frame must therefore be calculated as:

```text
window frame = Android content rectangle + measured host chrome
```

The Android aspect ratio must not be applied blindly to the complete outer
window. This is the difference between an edge-to-edge Android canvas and a
window that happens to have the same ratio as the guest.

## Primary sources

The following are the pinned public sources used for this contract.

### Apple platform behavior

- [`NSWindowDelegate.windowWillResize(_:to:)`](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowwillresize(_:to:)) receives a series of proposals during a live resize and lets the delegate return the constrained frame size.
- [`NSWindowDelegate.windowWillStartLiveResize(_:)`](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowwillstartliveresize(_:)) and [`windowDidEndLiveResize(_:)`](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidendliveresize(_:)) delimit the live-resize interval. Apple documents these as lifecycle hooks for preparing and cleaning up optimized drawing; the end callback may not have a drawing context, so post-resize work must be guarded.
- [`MTKView.autoResizeDrawable`](https://developer.apple.com/documentation/metalkit/mtkview/autoresizedrawable) controls whether MetalKit resizes the drawable textures with the view. It is an established API available under the macOS 27 deployment target, not a macOS 27-only API.
- [`CAMetalLayer.nextDrawable()`](https://developer.apple.com/documentation/quartzcore/cametallayer/nextdrawable()) returns a drawable when one is available. Drawable availability must be treated separately from a guest frame callback.
- [`CAMetalLayer.presentsWithTransaction`](https://developer.apple.com/documentation/quartzcore/cametallayer/presentswithtransaction) defaults to asynchronous presentation relative to Core Animation transactions. When enabled, the layer presents synchronously using the transaction current when the drawable's `present()` method is called. Apple documents the synchronization sequence as: commit the command buffer, call [`MTLCommandBuffer.waitUntilScheduled()`](https://developer.apple.com/documentation/metal/mtlcommandbuffer/waituntilscheduled()), then call [`MTLDrawable.present()`](https://developer.apple.com/documentation/metal/mtldrawable/present()). This is a synchronous scheduling wait and is a targeted synchronization recipe, not a universal performance recommendation.
- [`MTLDrawable.present()`](https://developer.apple.com/documentation/metal/mtldrawable/present()) and [`MTLDrawable.presentedTime`](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime) describe presentation and measurement. A callback or command-buffer completion does not prove that a frame reached a visible drawable.
- [`VZVirtualMachineView.automaticallyReconfiguresDisplay`](https://developer.apple.com/documentation/virtualization/vzvirtualmachineview/automaticallyreconfiguresdisplay) is the public Apple Virtualization path for automatic guest display reconfiguration. It is available before macOS 27; the repository may use it under its macOS 27 minimum without describing it as a new macOS 27 API.

### UTM and CocoaSpice

- [UTM commit `1c5e2150696cf86dc6e451212a8ad4555b2b63b2`](https://github.com/utmapp/UTM/tree/1c5e2150696cf86dc6e451212a8ad4555b2b63b2)
  - [`VMDisplayQemuMetalWindowController.swift`](https://github.com/utmapp/UTM/blob/1c5e2150696cf86dc6e451212a8ad4555b2b63b2/Platform/macOS/Display/VMDisplayQemuMetalWindowController.swift)
  - [`VMDisplayAppleDisplayWindowController.swift`](https://github.com/utmapp/UTM/blob/1c5e2150696cf86dc6e451212a8ad4555b2b63b2/Platform/macOS/Display/VMDisplayAppleDisplayWindowController.swift)
  - [`UTMQemuConfigurationDisplay.swift`](https://github.com/utmapp/UTM/blob/1c5e2150696cf86dc6e451212a8ad4555b2b63b2/Configuration/UTMQemuConfigurationDisplay.swift)
  - [`Graphics.md`](https://github.com/utmapp/UTM/blob/1c5e2150696cf86dc6e451212a8ad4555b2b63b2/Documentation/Graphics.md)
- [CocoaSpice commit `d8d29fc810047a3ddcebb351cdadc8fe4b4f308d`](https://github.com/utmapp/CocoaSpice/tree/d8d29fc810047a3ddcebb351cdadc8fe4b4f308d)
  - [`CSMetalRenderer.m`](https://github.com/utmapp/CocoaSpice/blob/d8d29fc810047a3ddcebb351cdadc8fe4b4f308d/Sources/CocoaSpiceRenderer/CSMetalRenderer.m)
  - [`CSDisplay.m`](https://github.com/utmapp/CocoaSpice/blob/d8d29fc810047a3ddcebb351cdadc8fe4b4f308d/Sources/CocoaSpice/CSDisplay.m)

### VirtualBuddy

- [VirtualBuddy commit `6a2e1a0144e70e875b4586c23da236e0e8d48e77`](https://github.com/insidegui/VirtualBuddy/tree/6a2e1a0144e70e875b4586c23da236e0e8d48e77)
  - [`SwiftUIVMView.swift`](https://github.com/insidegui/VirtualBuddy/blob/6a2e1a0144e70e875b4586c23da236e0e8d48e77/VirtualUI/Source/Session/Components/SwiftUIVMView.swift)
  - [`VirtualMachineSessionView.swift`](https://github.com/insidegui/VirtualBuddy/blob/6a2e1a0144e70e875b4586c23da236e0e8d48e77/VirtualUI/Source/Session/VirtualMachineSessionView.swift)
  - [`VBRestorableWindow+Resizing.swift`](https://github.com/insidegui/VirtualBuddy/blob/6a2e1a0144e70e875b4586c23da236e0e8d48e77/VirtualUI/Source/Components/HostingWindowController/VBRestorableWindow%2BResizing.swift)
  - [`ConfigurationModels.swift`](https://github.com/insidegui/VirtualBuddy/blob/6a2e1a0144e70e875b4586c23da236e0e8d48e77/VirtualCore/Source/Models/Configuration/ConfigurationModels.swift)

## What the open-source implementations actually do

### VirtualBuddy and the Apple backend in UTM

VirtualBuddy uses `VZVirtualMachineView`; its display view is not a custom
Metal renderer. The SwiftUI bridge passes an explicit
`automaticallyReconfiguresDisplay` value to the view. Its display model keeps
width, height, PPI, and the automatic-reconfiguration flag as separate
configuration fields, with automatic reconfiguration defaulting to false in
the inspected commit.

VirtualBuddy's window helper has point-accurate, pixel-accurate, and fit-screen
modes. It measures the window frame excess, converts the guest size into a
content size, preserves the guest aspect ratio, and clamps against the visible
screen frame. UTM's Apple backend uses the same public Virtualization property
and separately accounts for HiDPI and window chrome.

These implementations demonstrate that guest display reconfiguration is an
explicit mode. It is not a side effect of ordinary host window scaling.

### UTM QEMU and CocoaSpice

UTM's QEMU Metal path has two distinct policies:

- In fixed mode, it keeps the guest resolution and adjusts host scaling and
  `contentAspectRatio`. The renderer changes its viewport scale; the guest is
  not resized for every mouse movement.
- In dynamic mode, it allows the host window to resize, waits for the resize to
  settle, sends one guest resolution request through the SPICE guest agent, and
  waits for a display-size update. The inspected controller uses a one-second
  debounce and a five-second response timeout. The implementation also has a
  fallback because an accessibility-driven resize may omit the expected end
  notification.

UTM's QEMU controller uses `VMMetalView`/`MTKView`. It observes
`drawableSizeWillChange`, obtains the current render pass descriptor and current
drawable, encodes a command buffer, presents, and commits. It does not rebuild
the drawable for every resize event.

CocoaSpice wraps the guest IOSurface in a Metal texture and copies it with a
GPU blit into a private shadow texture. The source lifetime and the display
presentation lifetime are separated by command-buffer completion. The path
contains no CPU pixel readback in the inspected implementation. UTM's graphics
documentation describes consolidating updates before vblank; that documentation
supports the presentation policy, but it does not by itself prove a particular
MeoMeo frame rate.

## MeoMeo source findings

The following are source findings from the recovery checkout. They describe the
current implementation shape and are deliberately not runtime claims.

- [`Sources/EmulatorCore/PlayerWindowGeometry.swift`](../Sources/EmulatorCore/PlayerWindowGeometry.swift)
  contains `PlayerWindowChrome`, separate top/bottom/leading/trailing chrome,
  measured content/layout rectangles, a guest aspect-ratio policy, a bounded
  canvas size, a dominant resize-axis choice, and a fit operation intended to
  remove restored-frame gutters.
- [`Sources/OrbitApp/Views/PlayerWindowSizing.swift`](../Sources/OrbitApp/Views/PlayerWindowSizing.swift)
  installs a forwarding `NSWindowDelegate` proxy. Its source path observes
  `windowWillResize`, `windowWillStartLiveResize`, `windowDidResize`, and
  `windowDidEndLiveResize`; it latches the live-resize axis, defers
  reconciliation to the main queue, and uses generation checks when a window
  is detached or replaced.
- The same file has a child-only geometry diagnostic writer that replaces one
  JSON file and is disabled unless `ORBIT_PLAYER_GEOMETRY_LOG_PATH` is present.
  Source inspection also shows that its enabled write uses an atomic file
  replacement. The project contract below requires that file I/O remain out of
  resize and render critical callbacks; the diagnostic writer is therefore an
  evidence path to be deferred or isolated, not proof that the runtime already
  meets that contract.
- The bridge's published frame dimensions are used as the guest-size source,
  with the configured dimensions as the pre-first-frame fallback. This is the
  right separation for geometry, but it still needs actual runtime verification
  after the current host fix.

## Binding MeoMeo implementation contract

These decisions apply to the player display surface and must remain separate
from normal SwiftUI host controls.

1. **Fixed guest resolution is the default.** Resize the macOS window and the
   Metal viewport while Android keeps its configured display size. A future
   dynamic guest-resolution mode is research only; this document does not add
   a setting or feature for it.
2. **No letterboxing in the normal window.** Constrain the Android content
   rectangle to its guest aspect ratio and make it meet its display-region
   edges. Add measured native and SwiftUI chrome outside that rectangle. Do not
   stretch Android pixels or apply the guest ratio to the entire outer frame.
3. **Geometry updates are idempotent.** Compare the desired frame, content
   minimum, chrome, guest dimensions, and current window before writing. Do not
   call a frame or minimum-size setter when the effective value is unchanged.
4. **The live-resize delegate is the constraint path.** During
   `window.inLiveResize`, return the constrained frame from
   `windowWillResize`. Defer non-delegate frame writes, reconciliation, and
   content-minimum changes that would fight the user's drag. Mark the update
   pending and apply one guarded reconciliation after the live-resize interval.
5. **Coalesce the end update.** `windowDidResize` may observe many proposals,
   but it must not produce an unbounded queue of frame writes. The end path
   schedules at most one main-queue reconciliation per generation and drops
   stale work when the window or guest changes.
6. **Keep the resize axis stable.** Select the dominant width/height axis at
   the beginning of a live drag and retain it until the drag ends. Do not let
   diagonal pointer movement switch the axis and create oscillating dimensions.
7. **Keep drawable and guest resolution separate.** A drawable-size callback
   updates the Metal viewport and resource ownership. It must not implicitly
   issue an Android display resize request or recreate the guest Surface.
8. **Keep the presentation path asynchronous.** Do not add CPU pixel copies,
   `glFinish`, `waitUntilCompleted`, a synchronous GPU readback, or a blocking
   drawable wait to the resize/render critical path. Keep the IOSurface/Metal
   resource alive through command-buffer completion and drop superseded frames
   by generation.
9. **Treat `presentsWithTransaction` as a measured opt-in.** The public Apple
   sequence for synchronizing a `CAMetalLayer` with Core Animation is
   `commit` → `waitUntilScheduled` → drawable `present()`. It intentionally
   introduces a synchronous scheduling wait and is relevant when Metal content
   must line up with other Core Animation content. Do not enable it globally or
   replace `commandBuffer.present(drawable)` without a measured composition
   requirement and before/after presentation evidence.
10. **Keep critical callbacks free of I/O.** Resize delegates, drawable
    callbacks, and render callbacks must not perform atomic JSON replacement,
    logging that can block, or other filesystem I/O. Diagnostics may be
    coalesced and written by a deferred worker after the callback returns.
11. **Preserve the host icon decision.** Host controls continue to use the
    project's official bold Phosphor assets and existing filled variants. This
    resize contract does not authorize SF Symbols or custom control chrome.
12. **Do not change normal host UI architecture.** The Android display/input
    bridge remains the only AppKit bridge surface. The SwiftUI host continues
    to use the native controls and toolbar rules in
    [`macOS-27-UI-Guidelines.md`](macOS-27-UI-Guidelines.md).

## Verification boundary

The current evidence set includes the actual pre-change player image at
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/final-b629-gpu0039-gpu-host016-20261022/actual-resize-before.jpeg`.
The resize sample scope is recorded in
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/research/resize-20261022/before-sample-scope.json`.
The attempted Sky drag returned `noWindowsAvailable`; the process sample did
not establish that a live resize occurred, and it did not measure resize FPS,
jank, or drawable presentation.

Therefore the current source and evidence do **not** establish a successful
live-resize result. Before closing WINDOW-004, capture actual normal-window
screenshots before and after both resize directions, a running guest frame,
fullscreen exit, dynamic chrome changes, and the failure/empty state. Record
Android content edges, measured chrome, drawable size, unavailable drawable
counts, and positive `presentedTime` values separately from receive and draw
callbacks. Run the geometry tests and the macOS UI policy check, then repeat
the checks against the signed player. Do not convert a source inspection,
process sample, or black/occluded capture into a jank or 240 FPS claim.


## Host017 runtime check, 2026-10-22

Host017 was built from `06abcd0830ffcaf4f6b07f1049598c3b922639ba` and
installed in the owned b629/GPU0039 QA instance after a verified clean stop.
The canonical application was not changed. The thin instance kept its bundle
identity, UUID, nonce, authored Device icon, data directory, and IOSurface
settings; its manager resource reference advanced to the signed Host017
artifact. All 2,282 regular manager artifact files matched their manifest.
The source test run passed 17 geometry and six AppKit coordinator cases.

Android reached `sys.boot_completed=1`. Native AX zoom produced a 1,512 by
940 point frame, with 52 points of top chrome and 37 points of bottom chrome.
The calculated guest-plus-chrome frame was 1,512 by 939.5 points, within native
rounding. This verifies that state only; it is not a mouse-drag timing result.

The actual updated window capture had a black guest canvas while macOS
reported the window as occluded. The bounded observer recorded no positive
presentation sample. A subsequent Sky drag returned success without a changed
geometry payload. Therefore live-resize smoothness, rendered-edge acceptance,
keyboard focus, and failure-state acceptance remain incomplete. The scoped
receipt is [Host017LiveResizeQa-20261022.json](PrivateRecovery/Host017LiveResizeQa-20261022.json).
