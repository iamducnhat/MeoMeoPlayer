# MeoMeo DisplayWatcher

`DisplayWatcher` is a small, dependency-free Android 16 helper for the
managed guest. It is designed to run as a Java `app_process` entry point under
the existing authenticated, PID/session-fenced ADB command channel. It emits
the Android main logical display's rotation and real logical size as bounded
newline-delimited JSON (NDJSON).

It is a transport dependency only. It does not transform or capture pixels,
change the IOSurface protocol, inject input, grant root, open a TCP socket, or
poll ADB/`dumpsys`/sensors. It must remain opt-in until the host consumes and
validates the protocol in a disposable guest.

## Build

The repository's local Android SDK 36 and JDK are enough; no Gradle, network
fetch, signing key, or NDK is required:

```sh
GuestTools/DisplayWatcher/build.sh \
  --sdk "$HOME/Library/Android/sdk" \
  --output /tmp/MeoMeoDisplayWatcher.jar
```

The output is a raw JAR containing `classes.dex`, suitable for `app_process`.
The script refuses to write inside the checkout and never installs or starts
anything.

`Scripts/build-app.sh` invokes this build on every app build with a fresh
temporary output outside the checkout. It packages the JAR and its generated
`MeoMeoDisplayWatcherBuild.json` receipt together under the app's
`Contents/Resources/OrbitAppResources/` directory. A missing local Android
SDK, build-tools installation, or JDK causes the app build to fail before an
unverified or stale helper can be packaged.

## Bounded runtime QA

The opt-in acceptance harness for a disposable fixture is kept outside this
reusable source checkout by the fixture owner. Its default mode is a plan and
performs no ADB operation:

```sh
python3 <fixture-qa-root>/display_watcher_qa.py --plan
```

Only an explicit `--run` performs live work. The live command is fenced to the
fixture's recorded engine PID, runtime epoch, boot ID, ADB serial, and ADB
server port. It copies the helper into an external evidence directory, checks the
initial state and a same-generation heartbeat, drives all four WMS
`wm user-rotation lock N` values, then exercises both `stop` and stdin EOF. Original
rotation settings are restored in `finally`, and the remote helper is removed.
The harness must be run by the authenticated ADB/session owner after the
geometry QA owner releases the guest; it is not a substitute for that owner.

```sh
python3 <fixture-qa-root>/display_watcher_qa.py --run
```

The harness does not claim that a display callback is atomically paired with a
presented IOSurface frame. That remains a separate host transport acceptance
gate.

## Invocation

The host must push the exact build artifact through the existing authenticated
ADB session and keep the command's stdin open for the lifetime of the watcher.
The host owns the session and must fence the process to its instance/session
identity; this helper does not add a new authentication mechanism.

```sh
adb shell CLASSPATH=/data/local/tmp/MeoMeoDisplayWatcher.jar \
  app_process / dev.meomeoplayer.displaywatcher.Main \
  heartbeat_ms=5000
```

The host may send `stop\n`, `quit\n`, or `{"command":"stop"}\n` on stdin.
Closing stdin is the normal stop signal. EOF or a read error unregisters the
display listener and exits the looper. A broken stdout is detected by the
bounded five-second heartbeat and causes the same cleanup; the heartbeat does
not query `DisplayManager`.

The helper uses `ActivityThread.currentSystemContext()` when available and
falls back to the Android 16 source-defined `ActivityThread.systemMain()` plus
`getSystemContext()` path. This is the minimal Context bootstrap needed by a
plain `app_process` main method. It does not install a hidden-API exemption or
invoke private display transactions. After bootstrap it uses the public
`Context.getSystemService(DisplayManager.class)` and public
`DisplayManager.DisplayListener` API.

## NDJSON contract

Every orientation state line has this schema:

```json
{
  "schema": "meomeoplayer.guest-display-orientation.v1",
  "event": "initial|changed|unavailable",
  "display_id": 0,
  "generation": 1,
  "guest_uptime_ms": 123456,
  "rotation": 0,
  "logical_width": 1600,
  "logical_height": 900,
  "reason": null
}
```

`display_id` is always the Android default display (`Display.DEFAULT_DISPLAY`,
currently `0`). `rotation` is the public `Display.getRotation()` value in the
range `0..3`. `logical_width` and `logical_height` come from public
`Display.getRealSize(Point)`, whose result is adjusted for the display's
current rotation and WMS display state. `guest_uptime_ms` is
`SystemClock.uptimeMillis()`; it is monotonic guest uptime, not wall-clock
time.

`generation` starts at `1` for the first emitted state and is scoped to this
watcher process. It increments only when the emitted state changes. Duplicate
listener callbacks with the same availability, rotation, and dimensions are
suppressed. A removed or temporarily invalid main display emits:

```json
{
  "schema": "meomeoplayer.guest-display-orientation.v1",
  "event": "unavailable",
  "display_id": 0,
  "generation": 2,
  "guest_uptime_ms": 123789,
  "rotation": null,
  "logical_width": null,
  "logical_height": null,
  "reason": "main_display_unavailable"
}
```

The next valid display callback emits `initial` with the new state and the
next generation, establishing a fresh available baseline after the gap. Other
display IDs are ignored. `heartbeat` lines contain the schema, event, display
ID, current generation, and uptime only; consumers should ignore them for
orientation state.

The initial line is a snapshot read after listener registration. A subsequent
`changed` line is emitted from the framework listener callback. Android's
public listener has no pixel-transaction or SurfaceFlinger present barrier, so
these events identify the framework display state observed by this process;
they do not claim that an IOSurface frame with the same generation has already
been rendered or presented. A host must bind any future frame metadata and
input mapping to its own verified frame/session fence.

## Lifecycle and failure behavior

- display add/change/remove callbacks are serialized on the helper's main
  `Handler`; changes are read only on callback, never once per frame;
- duplicate states are coalesced without advancing `generation`;
- a missing/invalid display becomes `unavailable` and remains observable until
  a valid add/change callback arrives;
- stdout write failure, stdin EOF/error, or an explicit stop unregisters the
  listener, removes heartbeat callbacks, quits the looper, and returns;
- bootstrap or registration failure emits one `unavailable` record when
  possible, writes diagnostics to stderr, and exits after cleanup.

The helper intentionally has no pixel-orientation transform and no claim that
the event is atomically paired with the producer's raw IOSurface. That pairing
belongs to the later transport/host implementation and must be validated on a
real disposable Android 16 guest.

## Source references

The app_process launch shape follows scrcpy's documented Android server
contract (`CLASSPATH=... app_process / MainClass`). The listener and display
state are based on Android's public `DisplayManager.DisplayListener`,
`Display.getRotation()`, and `Display.getRealSize(Point)` APIs. Android's
`ActivityThread.systemMain()` and `getSystemContext()` are used only as the
source-backed bootstrap needed because a raw app_process main has no Activity
or Application context. No private post-transaction/barrier API was found or
used here.
