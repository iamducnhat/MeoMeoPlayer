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

Runtime acceptance is blocked by a reproduced Host GPU failure in the private
`new0018r1` candidate. LLDB observed `EXC_BAD_ACCESS` at
`FormatBase::actualAngleFormat()` with a null format receiver, reached from
ANGLE Metal's framebuffer blit. The render target existed but its `mFormat`
was null. This is a confirmed fault location, not proof of the underlying
cache/lifetime cause. Neither occlusion nor an EGL lock deadlock has been
established as its cause. The diagnostic VM ended after debugger detachment;
it did not supply a clean-shutdown or visual-acceptance result.

The primary instance remains stopped and protected. Do not mark ROOT-001 or
UI-002 complete, adopt the candidate, claim a passed 900-second run, or use
software rendering to satisfy this gate. Rebuild the affected GPU path and
perform fresh native IOSurface, consent, Store and rendered UI checks first.
