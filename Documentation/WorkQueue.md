# MeoMeoPlayer work queue

This queue records requested work. A queued item is not implemented or verified.

## ROOT-001 — Ask when an app requests root

- Status: **In implementation; booted-image acceptance pending**.
- Requested by the user on **21 October 2026**.
- Scope: Android root daemon, `su` client, and MeoMeo Root consent UI.

### User requirement

When an application that has not been granted root requests it, show a consent
dialog with **Allow** and **Deny**. The user must be able to decide at that point,
without opening MeoMeo Root first to grant access manually.

### Implementation state (21 October 2026)

Source now contains an authenticated pending-request flow in the daemon and
`su` client, a native consent activity, and a boot-started foreground service
with bounded long polling. The dialog offers Deny, Allow once, and Always allow.
The daemon binds the decision to the actual socket peer and request ID. Manual
grant/revoke management remains available. These changes are not a verified
runtime result until the rebuilt image passes the acceptance criteria below.

The 22 October disposable-instance check found another startup boundary: a
host-driven replacement of the platform-signed Root APK left its consent
watcher stopped. The host updater now explicitly requests foreground-service
activation after verifying the installed APK, including the already-current
digest path. Eight focused updater tests pass. An activation acknowledgement
is not proof that a dialog appeared or a command was approved; fresh-boot
ordinary-app acceptance is still required. Root remains version 0.5.2.

### Acceptance criteria for implementation

- Identify the requesting application in the dialog and bind the decision to
  the actual caller and its pending root request.
- Allow permits the pending request to continue; Deny returns a clear rejection
  to the requesting application.
- Dismissing the dialog or reaching a bounded timeout must not grant root.
- Retain manual grant/revoke management and respect the global root switch.
- Verify the dialog, approval, denial, timeout, and subsequent permission state
  with an ordinary Android test application in the running guest.

Allow once approves the waiting command. Always allow adds the UID to the
existing persistent grant list. Deny and dismissal must leave it ungranted.

### Scheduling

The user authorized implementation together with Android 16 SystemUI
modernization. Do not mark complete based on an APK compile or protocol unit
test alone: verify startup after boot without opening the manager first.

## UI-002: Android 16 system modernization

- Status: In implementation; OS build passed, rendered and runtime acceptance
  remain pending.
- Target: coherent guest design informed by Pixel Android 16, iOS 26/27 and
  current Huawei research, using Phosphor system glyphs. See
  `GuestVisualDesign.md`; the pinned Android 16 r4 platform remains in use.
- Scope: SystemUI, launcher, root app, shared overlays, supplied default
  wallpaper, and the revised Player icon. Settings stays largely intact.
- Acceptance includes density/font-scale, light/dark, orientation, IME,
  navigation, root consent, notifications, Quick Settings and Play Store.
- Host GPU must remain enabled. A native window or guest composition failure
  is a runtime blocker, not a reason to switch to software rendering.
- Source publication: private `iamducnhat` repository, with licensing,
  provenance and private-artifact review before any future public release.

### Current acceptance boundary (22 October 2026)

The current Linux build (`b659fd84-e90a-47a4-b0d0-6c723644055f`) integrates
Home 0.9.2 and Root 0.5.2 into the complete SystemUI image. The image and
support inputs have downloaded with their full SHA-256 values verified;
all 20 emulator-input inventory checks pass. The fresh userdata seed belongs
to this build. These are export-integrity results, not boot acceptance.
The platform-signed app resource checks pass for the density/font, RTL, IME
and lifecycle changes.

The host now rejects a resolution/DPI combination that leaves either logical
display edge below 225dp, before AVD creation or launch. It preserves supported
high-DPI layouts and reports the calculated workspace instead of silently
changing the configuration. Focused validation and runtime-preflight tests
pass; rendered failure-state verification remains pending.

The private `new0018r1` candidate reproduced a Host GPU failure. LLDB observed `EXC_BAD_ACCESS` at
`FormatBase::actualAngleFormat()` with a null format receiver, reached from
ANGLE Metal's framebuffer blit. The render target existed but its `mFormat`
was null. This is a confirmed fault location, not proof of the underlying
cache/lifetime cause. Neither occlusion nor an EGL lock deadlock has been
established as its cause. The diagnostic VM ended after debugger detachment;
it did not supply a clean-shutdown or visual-acceptance result.

The isolated `new0019` ANGLE library now rebuilds successfully from pinned
dependencies. The patch refreshes and validates the Metal read attachment
before the framebuffer blit. Its first 900-second native IOSurface workload
with Home 0.9.2 / Root 0.5.2 reached normal shutdown (runtime exit 0, no forced
netsim cleanup), with hardware ANGLE/Metal and unchanged package bytes. The
test itself **failed**: its three early pixel probes sampled black outer-edge
regions. A separate authenticated IOSurface snapshot showed actual Home
content, but does not replace the failed in-process gate. The harness now
samples bounded interior regions across the workload; the corrected long run
remains pending. This is a repair candidate, not a production stability claim.

The booted image confirms the Compose QS and expressive-tile flags are active,
along with the product resource overlays. Real QS tiles, editing, notifications
and media controls were inspected semantically. With normal window blur, ADB
and virtual-display captures can retain the underlying app pixels. A temporary
blur-disabled diagnostic rendered the real QS and notifications, but is not
normal-path acceptance and was restored. All four RenderEngine blur algorithms
showed the same capture mismatch. The baseline ANGLE comparison and independent
native IOSurface/gRPC captures remain necessary before assigning a root cause.

An actual Home capture exposed a separate wallpaper defect:
the framework's large-screen resource qualifiers selected the old image.
Fixing only the launcher or setting a wallpaper through ADB does not satisfy
the default-image requirement. The framework RRO now contains a single copy of
the supplied photograph and aliases for the three relevant AOSP qualifiers.
Build validation checks the generated vendor RRO rather than assuming its
resources are merged into the base framework APK. Offline mapping checks do
not establish activation by the running OverlayManager. Final image download,
fresh-boot default wallpaper and runtime overlay verification remain pending.

The primary instance remains stopped and protected. Do not mark ROOT-001 or
UI-002 complete, adopt the candidate, claim a passed 900-second run, or use
software rendering to satisfy this gate. Rebuild the affected GPU path and
perform fresh native IOSurface, consent, Store and rendered UI checks first.
