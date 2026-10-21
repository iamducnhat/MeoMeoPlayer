# Native Metal performance reference

This directory contains a standalone macOS Metal command-line reference for
the Android renderer comparison. The default mode is headless and creates one shared
`rgba8Unorm` 1600x900 render target and a fixed 1600x900 `depth32Float` depth
attachment, with one sample per pixel and no stencil attachment. It renders a
fullscreen triangle with vertices
`(-1,-1)`, `(3,-1)`, and `(-1,3)`. It does not use `MTKView`, AVFoundation,
QEMU, the production app, or the Android guest runtime.

The optional `--visible` mode opens one plain benchmark-only `NSWindow` whose
content is an `MTKView`. It has no host controls, toolbar, navigation, settings,
or production-app integration. The window is fixed to a 1600x900 drawable,
requests the configured display cadence (60 FPS by default in visible mode),
and closes only the window created by this benchmark when the bounded run ends.

The fragment shader uses the comparison workload exactly:

```metal
float2 uv = input.position.xy / float2(1600.0, 900.0);
float phase = float(frameIndex % 1000u) * 0.001;
float3 c = float3(uv, phase);
for (uint i = 0; i < iterations; ++i) {
    c = fract(
        c * float3(1.123, 1.456, 1.789) +
        c.yzx * float3(0.123, 0.234, 0.345) +
        float3(0.01, 0.02, 0.03)
    );
}
return float4(c, 1.0);
```

The Android-side attachment evidence is RGBA8, depth24, and samples0 (no
MSAA); the v1 report does not establish whether a stencil plane is present.
Metal reports the actual attachment contract in every JSON report:
`rgba8Unorm`, `depth32Float`, no stencil, and `rasterSampleCount` 1. The
single-sample Metal value is the no-MSAA equivalent of Android samples0. The
macOS 27 SDK marks `MTLPixelFormatDepth24Unorm_Stencil8` as never supported on
Apple Silicon and deprecated, so the native reference uses `depth32Float` and
records that format difference instead of claiming an exact depth24 match.
The depth attachment is cleared and discarded for every pass, while no depth
stencil state is bound and depth testing remains disabled; this includes the
attachment clear/discard cost without changing fragment ordering.

The marker occupies the first 384x48 pixels. The first 32 rows contain the
24-bit big-endian frame index, with each bit expanded to a 16x32 white or black
block. The next 16 rows are solid magenta. The final report validates the
marker in both possible readback corners and records whether Metal/readback
appeared top-left or bottom-left mirrored. The shader also reserves the
top-right 64x64 pixels as opaque black (`vec4(0,0,0,1)`) for the first-scene
validation region.

Build the arm64 macOS 27 binary outside the repository:

```sh
NativeRuntime/PerformanceReference/build-native-metal-reference.sh
```

The script writes the binary to
`~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/NativeReference/NativeMetalReference`.
The source has no `Package.swift` dependency and can also be compiled directly:

```sh
xcrun --sdk macosx swiftc \
  -target arm64-apple-macos27.0 \
  -parse-as-library \
  -O \
  -framework Foundation \
  -framework AppKit \
  -framework Metal \
  -framework MetalKit \
  NativeRuntime/PerformanceReference/NativeMetalReference.swift \
  -o ~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/NativeReference/NativeMetalReference
```

Example runs (the duration bound is enforced by the CLI):

```sh
NativeMetalReference \
  --iterations 32 \
  --duration 30 \
  --warmup 120 \
  --fps 0 \
  --output ~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/NativeReference/native-metal-32-unpaced.json

NativeMetalReference \
  --iterations 128 \
  --duration 30 \
  --warmup 120 \
  --fps 60 \
  --output ~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/NativeReference/native-metal-128-60fps.json
```

For a visible presentation reference, use the same shader contract with
`--visible`. This path is bounded by the same 180-second maximum:

```sh
NativeMetalReference \
  --visible \
  --iterations 32 \
  --duration 30 \
  --warmup 300 \
  --fps 60 \
  --output ~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/NativeReference/native-metal-visible-32-60fps.json
```

Visible reports retain the same device, workload, phase, CPU, GPU, and raw
frame-array fields as the offscreen report under the visible schema. They also
record the actual drawable pixel size, window content size, backing scale,
`NSScreen.maximumFramesPerSecond`, drawable IDs, callback host timestamps,
`MTLDrawable.presentedTime` values, callback intervals, and presented-time
intervals. `actualPresentedFPS` is populated only when callbacks provide at
least two nonzero `presentedTime` values. A zero-callback or all-zero result is
reported as unsupported/ unavailable; the CLI never substitutes the requested
60 FPS for missing presentation evidence.

The visible CPU sample ends after `present(drawable)` and `commit()` and does
not wait for GPU completion. GPU duration is collected from the completion
callback, and actual presentation is collected independently from
`addPresentedHandler`. After the duration timer pauses the MTKView, the
benchmark waits for a short callback drain window, then closes only its own
window and stops its own application run loop. A locked display, occluded
window, or unavailable presentation callback therefore remains visible in the
report instead of being treated as a valid presented-FPS result.

The CPU wall sample starts immediately before `drawPrimitives` and ends after
`endEncoding`, `commit`, and `waitUntilCompleted`. It therefore includes the
Metal draw encoding and synchronous GPU completion, matching the requested
GL-style wall boundary. A separate sample uses `MTLCommandBuffer.gpuStartTime`
and `gpuEndTime` after completion; this is reported as the GPU command-buffer
duration and must not be presented as the CPU wall result. Frame-start times,
intervals, and each frame's `phase` are retained as raw arrays, with p50, p95,
and p99 summaries for
CPU wall, GPU command-buffer, and frame intervals. Percentiles use linear
interpolation over the sorted samples.

Each JSON report also records the device name, macOS version, `hw.model`, Low
Power Mode state, thermal state, render-target/shader constants, source
SHA-256, full-texture SHA-256, tiny corner pixels, marker validation, and the
top-right opaque-black validation region. A short self-validation is enough to check shader compilation,
pipeline creation, command-buffer completion, and readback. Do not run the
reference concurrently with the Android VM benchmark when collecting the
comparison measurements. The visible path is a benchmark-only AppKit/MetalKit
surface and does not extend the production host UI or the Android display
bridge.

This reference isolates one native offscreen Metal shader workload. It does
not establish whole-emulator latency, display/present behavior, input timing,
guest boot behavior, AVFoundation capture cost, or online-game equivalence.
