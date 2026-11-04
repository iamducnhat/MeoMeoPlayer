# MeoMeoPlayer checkpoint — 30 October 2026

This document is the current checkpoint for the MuMu-inspired integration
work. It records bounded observations and open acceptance gates. It is not a
completion or release claim.

## Current acceptance state

| Area | Current result | Acceptance boundary |
| --- | --- | --- |
| Host build 3009 | **PASS for the observed host gates** | Installed host 3009 reached normal operation, automatically recovered from an injected display-bridge `SIGSTOP`, then recovered using Return after a second fault in the same VM epoch. This does not establish long-run stability. |
| Cross-process device store | **PASS for the tested synchronization path** | The manager and instance now observe the shared-store update across processes. Runtime identity and lifecycle state still require the normal runtime gates below. |
| Frame transport | **Copy path remains the default** | The owned-frame no-copy experiment is rejected for default promotion. Its measurements do not prove end-to-end zero-copy. |
| Android V12 build | **Compiled and locally verified** | Build and local checks passed; this is not runtime image acceptance. |
| Android V12 runtime | **REJECTED** | The first cold boot recorded ANRs in `com.android.phone` and Quickstep TouchInteractionService. A mixed-DPI rotation run crashed SystemUI when `ActivatableNotificationView.getClipPath()` passed a negative bottom-right corner radius to the geometry helper. There is no full 15-minute runtime pass. |
| H4 controls | **PASS for the exercised controls** | Actual tap, drag, `REL_WHEEL`, keyboard, and restart interactions were observed. A separate independent normal boot with explicit mixed settings also passed. These are control and interaction results, not Android image acceptance. |
| Google V12 | **Terminal build success only** | The successful result is remote-only and has not been adopted as the local image. It is not a distributable Google image. |
| Google V13 | **Pending** | The V13 fix and a new build are still required. |

The status labels above deliberately separate compilation, host behavior,
input/control evidence, and guest-image acceptance. A successful lower-level
check cannot promote a failed higher-level gate.

## Host checkpoint

Host build 3009 was installed and exercised through three bounded paths:
normal startup, automatic recovery after an owned display bridge was paused with `SIGSTOP`,
and manual recovery using Return after the second bridge fault. All three were observed within the same VM epoch. The result is
recorded as a bounded host pass, not as proof that every lifecycle transition
is race-free or stable over a long session.

The cross-process store change is also part of this checkpoint. An instance
settings write is propagated to the manager through the shared store while
preserving the device UUID and runtime identity. The implementation is split
between the manager model, the store monitor, and the runtime rather than
relying on a render-loop reload:

- [manager model](../Sources/OrbitApp/AppModel.swift)
- [instance app](../Sources/OrbitApp/InstanceApp.swift)
- [shared-store monitor](../Sources/EmulatorPlatform/DeviceStoreFileMonitor.swift)
- [device store](../Sources/EmulatorCore/DeviceStore.swift)
- [Android runtime](../Sources/EmulatorPlatform/AndroidRuntime.swift)

The host app remains ad-hoc signed and is not notarized. It must not be
described as a finished public macOS release until signing, notarization, and
the remaining runtime gates are complete.

## Display and performance boundary

The default presentation path still uses the established copy-based bridge.
The owned-frame Metal no-copy path remains an experiment and is rejected as a
default. The experiment can remove one admitted owned-frame-to-Metal copy in
some layouts, but it does not remove the engine/MMAP-to-owned-frame copy and
does not establish a zero-copy transport from Android to scanout.

The following claims remain unproven in this checkpoint:

- physical 240 FPS;
- end-to-end zero-copy presentation;
- native macOS or Apple Virtualization-level performance parity;
- a stable long-session frame rate under the target game workload.

The source-level display and input boundary is documented in the
[display bridge](../Sources/EmulatorPlatform/DisplayBridge.swift). Metrics
from callback, draw-entry, wall-completion, or host observation counts must
not be reported as physical game FPS.

## Android V12 image checkpoint

The V12 guest compiled and passed local build checks, but its runtime result is
rejected. The observed failures are:

1. the first cold boot records `com.android.phone` broadcast and Quickstep
   TouchInteractionService ANRs; a separate retained trace shows the WMS display
   thread waiting for SurfaceFlinger shader-cache priming through Host GPU;
2. mixed DPI plus rotation crashes SystemUI because an animated bottom-right
   corner radius becomes negative at `ActivatableNotificationView.getClipPath()`;
3. no full 15-minute runtime health pass has completed.

These are guest-image and SystemUI acceptance failures, not cosmetic notes.
The relevant implementation areas remain the [Android guest build
script](../Scripts/build-android-guest.sh), the [Quickstep readiness
patch](../GuestOS/navigation/quickstep-config-preload-readiness.patch), the
[Quickstep recents patch](../GuestOS/navigation/quickstep-modern-recents.patch),
and the [SystemUI patch tree](../GuestOS/systemui).

H4 separately exercised tap, drag, `REL_WHEEL`, keyboard, and restart flows.
An independent normal boot with explicit mixed settings also passed. Those
results show that the exercised control path can work in that QA setup; they do
not turn the rejected V12 runtime into an accepted image and do not waive the
TIS, DPI/rotation, or long-run gates.

## Google image and source boundary

The Google V12 build reached terminal success, but the result is remote-only
and remains unadopted. The V13 fix and a new build are pending. No Google
payload is part of the public source boundary; Google-bearing images and
artifacts remain local and private.

The portable V12 source candidate still contains twelve literal operator
paths inside the original source snapshot. Until those paths are removed or
parameterized and the resulting source is re-audited, the candidate must stay
private. This document intentionally uses relative source links and artifact
labels rather than operator filesystem paths.

## Open gates

The next acceptance work is bounded by these gates:

1. fix the V12 native-boot/TIS ANR and repeat a clean runtime boot;
2. sanitize transient animated corner radii at the SystemUI boundary and
   repeat the mixed-DPI/rotation test without a SystemUI process restart;
3. complete a full 15-minute runtime health pass with logs and input checks;
4. keep H4 control evidence separate from guest-image acceptance;
5. complete and adopt the V13 Google-image build only within the private local
   image boundary;
6. repeat host lifecycle and display checks after the guest fixes;
Physical-FPS, zero-copy, and performance-parity claims require separate
measurements. Developer ID signing and notarization remain distribution
limitations; the currently authorized delivery is a private development release.

## Evidence labels

The current checkpoint refers to the following evidence classes:

- `host3009-normal-auto-sigstop-return`: bounded host lifecycle observation in
  one VM epoch;
- `V12-runtime-rejected-native-boot-TIS-ANR`: rejected guest runtime result;
- `H4-input-restart-controls`: exercised input and restart controls;
- `V12-Google-terminal-only`: remote-only Google build result;
- `V13-pending-build`: pending fix and new build.

These labels identify evidence classes, not release artifacts. Source builds,
terminal success, screenshots, and control probes remain subordinate to the
runtime acceptance gates above.

## Build and source map

- [host build script](../Scripts/build-app.sh)
- [Android guest build script](../Scripts/build-android-guest.sh)
- [manager model](../Sources/OrbitApp/AppModel.swift)
- [instance app](../Sources/OrbitApp/InstanceApp.swift)
- [runtime lifecycle](../Sources/EmulatorPlatform/AndroidRuntime.swift)
- [display and input bridge](../Sources/EmulatorPlatform/DisplayBridge.swift)
- [cross-process store monitor](../Sources/EmulatorPlatform/DeviceStoreFileMonitor.swift)
- [guest SystemUI patch tree](../GuestOS/systemui)

No completion claim is made by this checkpoint. Release status will be updated only after the required runtime gates pass.
