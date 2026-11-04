# MeoMeo Performance Probe

`dev.meomeoplayer.performanceprobe` is an offline Android workload used to
exercise the guest display path. It is an ordinary app UID: there is no root
helper, account access, network permission, runtime permission, Gradle
dependency, or emulator start in this directory. Its exported result bridge is
read-only, protected by `android.permission.DUMP`, and additionally accepts
only shell UID, root UID, or its own UID. The bridge exposes the current run's
exact result/sample filenames and never accepts an arbitrary private path.

Build it with the repository's local Android SDK 36 tools:

```sh
GuestTools/PerformanceProbe/build.sh \
  --sdk "$HOME/Library/Android/sdk" \
  --output "$HOME/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/MeoMeoPerformanceProbe.apk"
```

The same output argument is also accepted as `--build <apk-path>` for a small
CLI-style invocation.

The build script requires `platforms/android-36/android.jar` and
`build-tools/36.1.0`. It compiles the Java sources with the local JDK, runs
`d8`, packages with `aapt2`, aligns and signs with a temporary debug key, and
verifies the APK. It never installs the APK, starts an emulator, or fetches
anything from the network.

## Intents

The exported launcher Activity accepts these `am start` extras. `mode` is
`scroll` or `gpu`; the default is `scroll`. `run_id` becomes part of all result
file names after safe-character filtering. `warmup_ms` defaults to 5000 and
`duration_ms` defaults to 30000. The effective run is bounded to 120 seconds.
GPU mode defaults to `finish_each_frame=true`, which records the wall interval
through `glFinish`. Set `finish_each_frame=false` for the asynchronous draw
submission workload; that path does not call `glFinish` on the timed frame and
records `draw_submission_wall_ns` separately. Its completion arrays and
completion statistics remain empty by design.

```sh
adb shell am start -n dev.meomeoplayer.performanceprobe/.MainActivity \
  --es mode scroll \
  --es run_id scroll-001 \
  --ei warmup_ms 5000 \
  --ei duration_ms 30000

adb shell am start -n dev.meomeoplayer.performanceprobe/.MainActivity \
  --es mode gpu \
  --es run_id gpu-128 \
  --ei iterations 128 \
  --ei warmup_ms 5000 \
  --ei duration_ms 30000

adb shell am start -n dev.meomeoplayer.performanceprobe/.MainActivity \
  --es mode gpu \
  --es run_id gpu-128-async \
  --ei iterations 128 \
  --ez finish_each_frame false \
  --ei warmup_ms 5000 \
  --ei duration_ms 30000

# Optional guest frame-rate request for the probe-owned GPU SurfaceView.
# Omit this extra for the default behavior.
adb shell am start -n dev.meomeoplayer.performanceprobe/.MainActivity \
  --es mode gpu \
  --es run_id gpu-240 \
  --ei target_fps 240 \
  --ei warmup_ms 5000 \
  --ei duration_ms 30000

# Optional diagnostic strategy. This keeps the initial request above, then
# posts exactly one second Surface.setFrameRate request after the second
# Renderer.onDrawFrame entry (the first GLSurfaceView callback has returned).
# It does not sleep, call glFinish, or reapply on every frame.
adb shell am start -n dev.meomeoplayer.performanceprobe/.MainActivity \
  --es mode gpu \
  --es run_id gpu-240-reapply \
  --ei target_fps 240 \
  --es target_fps_strategy reapply-after-first-swap \
  --ei warmup_ms 5000 \
  --ei duration_ms 30000
```

GPU iterations accepted by the workload are `0`, `32`, `128`, and `512`.
Malformed values are bounded to the nearest supported tier and the effective
value is recorded in the result. The probe owns its Activity composition area,
hides only that Activity's system bars, and requests cutout layout so a
1600x900 backing surface can be validated without an inset assumption.

## Workloads and timing

The scroll mode uses a native `ListView` with 10,000 rows. `ProbeRowView`
instances are recycled by `BaseAdapter`; each bind draws deterministic color,
image-like tile, and geometry accents. A `Choreographer` callback scrolls by a
fixed amount and reverses direction on a fixed two-second period. The callback
sequence is a cadence signal and is never reported as proof that a frame was
presented.

The GPU mode uses `GLSurfaceView` with GLES 3, a fullscreen triangle, and
`holder.setFixedSize(1600,900)`. Its EGL chooser enumerates every RGBA8/window
candidate, accepts only a GLES2-or-GLES3-compatible config with no sample
buffers and no samples, and selects the lowest available depth/stencil
attachment. This matches the device's native `GLSurfaceView` attachment
semantics while avoiding an unverified depth assumption. The complete
candidate list and selected renderable/surface/depth/stencil/sample attributes
are recorded in the result; if no candidate exists, the chooser logs all
attributes and fails clearly. The fragment shader keeps the exact contracted
ALU:

```glsl
vec2 uv=gl_FragCoord.xy/vec2(1600,900);
vec3 c=vec3(uv,phase);
for(int i=0;i<iterations;i++) c=fract(c*vec3(1.123,1.456,1.789)+c.yzx*vec3(0.123,0.234,0.345)+vec3(0.01,0.02,0.03));
```

`phase=(frameIndex%1000)*0.001`. The first triangle is drawn at each frame,
then `glFinish` is called. The recorded completion interval is
`System.nanoTime()` immediately before `glDrawArrays` through the return from
`glFinish`. It is wall completion including driver/queue work, not a pure GPU
timer. Renderer, vendor, version, extensions, actual surface dimensions,
requested/observed EGL color/depth/sample attributes, and GL errors are saved.
If an extension advertises a timer query it is recorded as advertised, but no
timer-query sample is reported without a supported public Java GLES entry point.

The same GPU result also records a bounded, read-only GLES 3 capability snapshot
under `gl.limits`. It queries `GL_MAX_TEXTURE_SIZE`,
`GL_MAX_CUBE_MAP_TEXTURE_SIZE`, `GL_MAX_RENDERBUFFER_SIZE`,
`GL_MAX_VERTEX_ATTRIBS`, `GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS`,
`GL_MAX_VERTEX_UNIFORM_COMPONENTS`, `GL_MAX_FRAGMENT_UNIFORM_COMPONENTS`,
`GL_MAX_DRAW_BUFFERS`, `GL_MAX_COLOR_ATTACHMENTS`, `GL_MAX_VIEWPORT_DIMS`,
and `GL_NUM_EXTENSIONS` while the probe's GLES context is current. The JSON
uses `max_viewport_dims` as a two-element `[width,height]` value. A failed or
invalid query is `null` and is described in `gl.limits.query_errors`; zero is
never used as a missing-value sentinel. This keeps capability comparisons
honest when a driver rejects a query.

`gl.extension_enumeration` records the extension enumeration method and errors.
A well-formed non-empty `GL_EXTENSIONS` string remains under the existing
`gl.extensions` key. If that string is empty, padded, contains control
characters, or has ambiguous whitespace, the probe attempts the bounded GLES 3
`glGetStringi(GL_EXTENSIONS, index)` path using `GL_NUM_EXTENSIONS`. It records
at most 512 names and sets `truncated` when the reported count is larger. The
observation does not enable extensions, alter feature selection, or claim
hardware emulation; scroll runs and non-GPU results keep the new objects `null`
because no GLES context is created.

After the ALU, the shader writes validation markers. In screenshot coordinates
with `(0,0)` at the top left, the 24-bit big-endian frame counter occupies the
top 32 pixels, with one 16-pixel-wide bit cell centered at
`x=bit*16+8`, `y=8`; the magenta validation cell is centered at `x=8`, `y=40`;
and the optional top-right 64x64 touch feedback square is centered at
`x=1568`, `y=32`. Black marker/touch output is opaque RGBA `(0,0,0,1)`.
The touch path records a
monotonic Android event receipt timestamp, event timestamp, coordinates, and
sequence toggle; it is auxiliary to the workload.

`FrameMetrics` captures `TOTAL_DURATION`, `DRAW_DURATION`,
`SWAP_BUFFERS_DURATION`, `GPU_DURATION` when available, plus intended-vsync,
vsync, deadline, and callback timestamps. Warmup and measured arrays are
separate. Those values describe Window `FrameMetrics` callbacks and do not
measure GLES `SurfaceView` presented frames. Choreographer intervals are also
separate cadence records. GPU draw-completion samples are separate again;
asynchronous runs additionally expose draw-submission samples.

When `target_fps` is present and is between 30 and 240, the GPU workload asks
the probe-owned `SurfaceView` surface for that frame rate with
`Surface.setFrameRate`. The request is recorded together with the Android
`Display` supported modes, active mode, each mode's ID/width/height/
`refreshRate`, and `Display.getRefreshRate()`. The request is advisory: an
observed active mode is reported as metadata and is not treated as proof that
SurfaceFlinger presented at that rate. The probe never invents an unknown mode
or certifies physical scanout.

GPU runs also record bounded `GLSurfaceView.Renderer.onDrawFrame` entry
timestamps and intervals, separately for warmup and measured time. The result
contains the measured entry count and the scheduled/observed wall window after
warmup. This is guest callback/draw throughput; it is explicitly not
SurfaceFlinger present rate, game FPS, or physical scanout. The entry sample
array is capped at 65,536 samples per phase. Existing `glDrawArrays` through
`glFinish` completion timing, asynchronous draw-submission timing, shader, and
frame-barcode fields remain unchanged.

When `target_fps` is present, the result also includes a bounded
`frame_rate_diagnostic` trace with at most 128 lifecycle events: the surface
change, each actual `Surface.setFrameRate` call, the first two renderer draw
entries, and `DisplayManager.DisplayListener.onDisplayChanged` callbacks.
Each event records the Android active-mode refresh rate and
`Display.getRefreshRate()` value observed at that event. The
`reapply-after-first-swap` strategy posts exactly one second request after the
second `onDrawFrame` entry, then permits at most four display-change-triggered
reapply callbacks per surface generation. Consecutive display-change events
within a bounded coalescing window share one callback; callbacks from a
destroyed or replaced surface are discarded by a lifecycle generation fence.
If the handler dispatches a callback before its coalescing deadline, the probe
records the early outcome and retries the same generation after the remaining
deadline interval, with a separate bounded retry budget; it never spins or
silently leaves the pending callback wedged. The early-retry counters are
diagnostic scheduling telemetry and do not claim a display-rate change.
The diagnostic records the trigger (`initial`, `first-swap`, or
`display-change`), scheduled/coalesced/budget-exhausted outcomes, callback
outcomes, and the bounded policy counters. That entry is a Java callback
boundary after the first GLSurfaceView callback has returned (and therefore
brackets the normal
GLSurfaceView swap path); Java callback timing still does not prove a physical
display scanout rate. The default strategy remains `initial`, with only the
first request. No per-frame Display polling is added. This policy changes
request lifecycle handling in the benchmark probe; it does not establish an
engine/game performance improvement.

The host runner exposes the request as an optional bounded argument. It adds
the `target_fps` intent extra only when supplied and only validates the new
request/display/entry telemetry for that opt-in GPU path; runs without the
flag continue to accept schema-v1 probe receipts, including the prior v5 APK:

```sh
python3 Scripts/run-performance-workloads.py \
  --live --apk /path/to/MeoMeoPerformanceProbe.apk \
  --modes gpu --gpu-iterations 128 --target-fps 240

# Explicitly opt into the bounded reapply diagnostic strategy. The runner
# validates the policy counters, trigger/outcome records, bounded request count,
# and trace cap.
python3 Scripts/run-performance-workloads.py \
  --live --apk /path/to/MeoMeoPerformanceProbe-provider-v6.apk \
  --modes gpu --gpu-iterations 128 --target-fps 240 \
  --target-fps-strategy reapply-after-first-swap
```

## Private result files

On normal completion or an Activity teardown, the probe writes only to its
private app files directory:

```text
files/results-<run_id>.json
files/samples-<run_id>.csv
files/samples-<run_id>.json
```

`run-as` can read these files only when the APK is built debuggable. The
benchmark APK above is deliberately non-debuggable. With a non-root ADB
daemon, the runner first verifies the read-only result ContentProvider using:

```text
content://dev.meomeoplayer.performanceprobe.results/capability
```

It then reads only the authorized run's three exact filenames through that
provider. A root-owned runner can still read this probe's private files
directly with UID 0, preserving the original root path:

```sh
adb shell su 0 ls -l /data/user/0/dev.meomeoplayer.performanceprobe/files/
adb shell su 0 cat /data/user/0/dev.meomeoplayer.performanceprobe/files/results-gpu-128.json
adb logcat -s MeoPerf:I '*:S'
```

The exact path is `/data/user/0/dev.meomeoplayer.performanceprobe/files/` for
the current artifact; substitute the requested run ID in the file name. This
root reader is for this benchmark's own private files only and is not an app
permission or production launcher path. The host runner performs the provider
or `run-as` capability check before starting a workload; a non-debuggable APK
without either reader fails at preflight instead of waiting for a result poll
deadline.

The result JSON includes timing boundaries, effective mode and iterations,
sample counts and min/p50/p95/max/mean statistics, actual drawable/view and
surface-frame bounds, EGL/GL metadata, error counts, marker contract, and the
raw-file names. `samples-*.json` contains the raw warmup/measured arrays. A
`MeoPerf` `RUN_START` line is emitted when the run is armed and a `RESULT` line
is emitted only after the private files are written.
