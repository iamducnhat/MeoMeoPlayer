# MeoMeo Touch Receipt Probe

`TouchReceiptProbe` is a QA-only Android guest tool for validating the real
logical-to-physical input path during display rotation. It is deliberately
separate from the performance workload and does not change the managed guest,
host bridge, system UI, or device configuration.

The Activity is orientation-neutral:

- it does not declare `screenOrientation`;
- it does not declare `orientation` in `configChanges`;
- it is resizeable;
- it does not hide status or navigation bars;
- it does not create a fixed-size `Surface`;
- it requests no permission and has no provider, socket, root helper, or
  network dependency.

Android can therefore recreate the Activity for each real WMS rotation. The
probe records a lifecycle/window line after each recreation, including the
current display rotation, real display size, window bounds, visible display
frame, root view bounds on screen, view size, system-bar/cutout insets, and the
window's focus state. Focus transitions are recorded from the Activity's real
`onWindowFocusChanged` callback. The callback state is preserved as its own
receipt before a later posted line records any settled layout geometry.

This source revision is QA version `2026102601` (`1.0.2-qa`).

## Build

The build uses only the local Android SDK 36 platform, build-tools 36.1.0,
JDK, and the standard command-line tools. It never installs the APK, starts an
emulator, runs ADB, downloads dependencies, or writes into the source checkout.

```sh
GuestTools/TouchReceiptProbe/build.sh \
  --sdk "$HOME/Library/Android/sdk" \
  --output "/tmp/MeoMeoTouchReceiptProbe.apk"
```

The output is signed with a temporary debug key created inside the build's
temporary directory. The resulting APK is intentionally `debuggable` so the
authenticated QA owner can use `run-as` to read the app's private file. There
is no exported result provider and no URI grant.

## Start and read a run

The run ID must match `[A-Za-z0-9][A-Za-z0-9_.-]{0,95}`. The host should pass a
fresh ID for every rotation campaign:

```sh
adb shell am start \
  -n dev.meomeoplayer.touchreceiptprobe/.MainActivity \
  --es run_id logical-touch-20261024-001
```

The probe writes one JSON object per line to:

```text
/data/user/0/dev.meomeoplayer.touchreceiptprobe/files/touch-receipt-logical-touch-20261024-001.json
```

Because the APK is debuggable, the QA owner can read that exact file without a
provider or broad permission:

```sh
adb shell run-as dev.meomeoplayer.touchreceiptprobe \
  cat files/touch-receipt-logical-touch-20261024-001.json
```

The file is JSON Lines. Every object has the schema
`meomeoplayer.touch-receipt.v1`, the exact `run_id`, an activity instance UUID,
monotonic and wall-clock receipt timestamps, and a `state` object. `kind` is
one of `activity`, `window_state`, `touch`, or `scroll`.

Touch lines record `down`, `pointer_down`, `up`, `pointer_up`, and `cancel`.
Move events are intentionally omitted to keep the diagnostic bounded. Each
touch line contains the Android `action_code`, `action_index`, `pointer_index`,
`pointer_id`, `event_time_nanos`, local view coordinates, the reconstructed
screen coordinates, the raw display coordinates returned by
`MotionEvent.getRawX(pointerIndex)` / `getRawY(pointerIndex)`, pressure, and
event size. `cancel` records every pointer still present in the cancel event.
Lifecycle and window lines keep `raw_x` and `raw_y` as `null`.

Scroll lines are emitted from the real `View.onGenericMotionEvent` callback for
`ACTION_SCROLL`. They contain the Android `source`, `device_id`,
`axis_vscroll`, and `axis_hscroll` values together with the action and event
timestamp and the complete `state` snapshot. The probe accepts at most 256
scroll events per run so a noisy wheel or trackpad cannot grow the private
receipt without bound. The view also shows a small on-screen counter after the
first received scroll (`Scroll N • V ... • H ... • r...`) so a host screenshot
can distinguish an actual guest callback from a host-side injection attempt.

`state` contains:

```text
rotation
display_id
display_real_width / display_real_height
window_has_focus
view_width / view_height
window_bounds
visible_display_frame
view_bounds_on_screen
insets { left, top, right, bottom }
```

The local coordinates are the coordinates that Android delivered to the
orientation-neutral view. `raw_x` and `raw_y` are the coordinates Android
reported in display space for the same pointer. A host acceptance runner should
compare them with the logical points submitted through
`DisplayBridge.sendLogicalTouch`, after first verifying that the recorded
focus, rotation, view bounds, and display geometry match the current
`DisplayWatcher` state. A focus callback is evidence that the guest Activity
received a focus transition; it does not by itself prove that the host window
was focused at the same instant.

This tool is a diagnostic receiver. It does not inject input, alter rotation,
grant root, access `/proc`, or provide any emulator control API.
