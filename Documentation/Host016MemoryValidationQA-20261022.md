# Host016 memory-floor validation QA — 22 October 2026

This note records the actual failure-path validation of the Host016 Android
memory contract. It is a private operational record. The screenshots, signed
application bundles, managed guest image, and runtime data remain outside Git;
this document points to those evidence files without copying them into the
source checkout.

## Scope and build identity

The Host016 candidate contains the validated guest memory floor introduced by
`ebd1997` and the separate upper-bound error wording from `c414bd8`. Values
below `1024 MB` must be rejected before the runtime writes an AVD
configuration or starts an Android engine. The expected user-facing rejection
for this fixture is:

> Android needs at least 1 GB of memory to start. The current setting is 512 MB;
> choose 1024 MB or more, then try again.

The packaged candidate and its provenance are:

- application artifact:
  `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/AppBuild-finalhost016-20261022/MeoMeoPlayer.app`;
- Host016 package receipt:
  `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/AppBuild-finalhost016-20261022/finalhost016-receipt.json`;
- artifact manifest SHA-256:
  `45f59c846b7771916770a6a18e7190218efafb5f375c63b1e90a6d3e27b7d67f`;
- source manifest SHA-256:
  `5dac54b9a9c1128f37cedbfc64d6be2bd1aa886e59ce778c9b3221503c8d306c`;
- frozen source base commit:
  `f08dd6207c0c889abc905347213d1712c49d225d`;
- memory-floor commit: `ebd1997`;
- memory upper-bound wording commit: `c414bd8`.

The Host016 package evidence contains 114 focused host tests and 44 memory
contract tests. The 44 memory tests are `IdentityStoreTests` (13),
`AndroidRuntimeIdentityTests` (21), and `AndroidRuntimeStartupFailureTests`
(10). All 158 recorded tests completed with zero failures in their respective
logs. The package also passed its macOS 27 policy, resource, signing, and
minimum-OS checks. Those build checks are evidence for the candidate package;
they are not a normal guest boot or performance result.

## Private fixture

The parent-owned fixture was prepared from the Host016 manager and an offline
copy-on-write copy of the managed system used by the Host015 storage-floor
fixture. Its preparation receipt is:

`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host016-memory-floor-qa-20261022/host016-memory-floor-qa-receipt.json`

The stopped child bundle and parent handoff are:

- `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host016-memory-floor-qa-20261022/Instances/4f78dadc-b736-4f85-8c9b-ac2217617b7f/MeoMeo Android Device.app`;
- `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host016-memory-floor-qa-20261022/host016-memory-floor-parent-handoff.json`.

The fixture used:

- instance ID `4F78DADC-B736-4F85-8C9B-AC2217617B7F`;
- private bundle ID
  `dev.meomeoplayer.instance.4f78dadcb7364f858c9bac2217617b7f`;
- `memoryMB = 512`, with the contract minimum at `1024 MB`;
- `diskGB = 6`;
- Host GPU mode and root enabled;
- Android API 36 managed package `meomeoplayer;android-16;arm64-v8a`;
- `1600 × 900` at `DPI 240`;
- the Host016 `Device` icon payload and a manager path pointing to the Host016
  application.

No runtime instance directory, AVD home, session file, or guest userdata was
created during preparation. The preparation did not call ADB or start a VM.

## Actual parent-owned QA result

The actual runtime check completed at
`2026-10-22T13:38:36.296069Z`. The authoritative verdict is:

`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host016-memory-floor-qa-20261022/parent-actual-memory-verdict.json`

The verdict records these observed facts:

1. The native child app displayed the expected 512 MB memory-floor rejection.
2. The observed text matched the contract exactly:
   `Android needs at least 1 GB of memory to start. The current setting is 512 MB; choose 1024 MB or more, then try again.`
3. Retrying the Start Device action returned the same rejection.
4. The verdict contained no runtime-instance paths, AVD-home paths, or session
   paths, and no owned child process remained.
5. The child was closed through native `Cmd-Q`; the app was not reopened after
   the absence check.
6. The canonical D53 engine remained alive. Its device-store hash was observed
   as `648de37c49a177737d2e20dc8fc0d44f7c2f0ee66aa0c1fc7f92476f6f5d4a20`.

The actual failure screenshot is:

`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host016-memory-floor-qa-20261022/actual-memory-floor.jpeg`

The keyboard/accessibility capture and its observation are:

- `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host016-memory-floor-qa-20261022/actual-keyboard-state.jpeg`;
- `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host016-memory-floor-qa-20261022/actual-keyboard-state.json`.

The app-targeted `Ctrl+F5` and `Tab` probes did not change AX window focus.
Computer Use app-targeted keys do not invoke global shortcuts, so Full
Keyboard Access and native toolbar keyboard focus remain unverified. Raising
the observed window also left focus at the window level. This is an open
accessibility check, not evidence that the memory validation failed.

## Acceptance boundary

This is a pass for the bounded packaged memory-floor failure path: the actual
Host016 child shows the short actionable error, retry reaches the same
preflight rejection, and the invalid configuration does not create an AVD,
runtime session, or engine process. The test demonstrates the new memory
contract in a real native failure window while preserving Host GPU selection
in the fixture.

It does not establish successful Android boot, Host GPU frame presentation,
normal-window rendering, root behavior, Play Store behavior, device
attestation, Play Integrity, sustained frame rate, or a 240 FPS result. It
also does not close the Full Keyboard Access or native toolbar focus gate.
Those claims require their separate live evidence. The canonical D53 runtime
was left untouched while this fixture was checked.
