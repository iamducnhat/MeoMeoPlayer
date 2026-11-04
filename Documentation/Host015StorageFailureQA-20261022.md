# Host015 storage-floor failure QA — 22 October 2026

This note records the actual failure-path validation for Host015's Android
storage preflight. It is a private operational record and deliberately points
to the QA evidence outside Git; the screenshots, signed applications, guest
images, and runtime data were not copied into the repository.

## Scope and build identity

Host015 implements the Android API 36 managed-image storage contract. A
configuration below the six-gigabyte minimum is rejected in
`AndroidRuntime.prepare`, before an AVD directory or runtime configuration is
created. The user-facing rejection is:

> Android needs at least 6 GB of storage to set up. The current 4 GB setting is
> too small; choose 8 GB or more, then try again.

The tested fixture used:

- device ID `483CFAE4-6C75-4A0E-82A6-2ABDADF0E45F`;
- Android API 36, managed package `meomeoplayer;android-16;arm64-v8a`;
- Host GPU mode, root enabled, and a requested `4 GB` data disk;
- Host015 source revision `d5965a79d04e7a924229b22f21d98dfcb9e037e2`;
- application artifact
  `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/AppBuild-finalhost015-20261022/MeoMeoPlayer.app`;
- Host015 receipt
  `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/AppBuild-finalhost015-20261022/finalhost015-receipt.json`.

The Host015 build receipt records 147 focused tests, 114 acceptance-focused
tests, 33 storage/copy tests, and a passing macOS host UI policy check. This
document does not expand those checks into a normal Android boot or a GPU
performance claim.

## Actual parent-owned QA result

The parent runtime run completed on 22 October 2026 at
`2026-10-22T12:54:40.061193Z`. The authoritative verdict is:

`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host015-storage-failure-qa-20261022/parent-actual-failure-verdict.json`

It records the following observed facts:

1. The actual failure copy was visible in the running native child app.
2. Retrying returned the same early storage error.
3. The verdict contained no runtime-instance paths, AVD-home paths, session
   paths, or owned child processes at the end of the run.
4. `Cmd-Q` was sent. A subsequent `get_app_state` call was an erroneous reopen
   attempt and returned `procNotFound`; no further GUI probe followed.
5. `Tab` was delivered, but accessibility focus stayed on the window. Full
   Keyboard Access was not verified.

The actual failure screenshot is kept at:

`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host015-storage-failure-qa-20261022/actual-storage-failure.jpeg`

The keyboard-state screenshot and its accessibility observation are kept at:

- `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host015-storage-failure-qa-20261022/actual-keyboard-state.jpeg`
- `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host015-storage-failure-qa-20261022/actual-keyboard-state.json`

The preparation and packaging receipts remain alongside that evidence:

- `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host015-storage-failure-qa-20261022/host015-storage-failure-qa-receipt.json`
- `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/host015-storage-failure-qa-20261022/host015-storage-instance-receipt.json`

The child bundle was packaged from the Host015 manager artifact with the
instance identity and Device icon resources. Its preparation receipt records
that this worker did not open the app, start Android, call ADB, or touch the
canonical store. The parent-owned actual run is the source of the UI and
keyboard observations above.

## Acceptance boundary

This is a pass for the bounded low-storage failure path: the app exposes a
short actionable message, retry reaches the same preflight rejection, and the
failure does not create an AVD/runtime session. It does not prove successful
Android boot, Host GPU rendering, frame presentation, sustained frame rate,
Play Store behavior, root behavior, or 240 FPS. Full Keyboard Access remains
an open accessibility check because the actual run only established that Tab
was delivered while AX focus remained on the window.

The Host015 source scope keeps the Host GPU path intact and does not add a
software-rendering fallback. Any normal-boot or renderer acceptance must be
recorded by its separate runtime evidence rather than inferred from this
preflight failure test.
