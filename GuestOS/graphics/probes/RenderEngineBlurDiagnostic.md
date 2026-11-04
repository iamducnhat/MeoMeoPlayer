# RenderEngine blur diagnostic

This directory contains a candidate-only patch for the pinned Android 16 r4
RenderEngine test. It adds a small, strict GPU diagnostic to
`libs/renderengine/tests/RenderEngineTest.cpp`; it does not change RenderEngine,
Skia, ANGLE, SurfaceFlinger, a product package, or a build file in this
repository.

The fixture is deliberately limited to the actual diagnostic path:

- `GraphicsApi::GL` with `SkiaBackend::Ganesh` and `Threaded::No`.
- `BlurAlgorithm::Kawase` and `BlurAlgorithm::KawaseDualFilterV2`.
- A GPU `GraphicBuffer` output at `160 x 90`.
- Both solid-color layers and the official-style `GraphicBuffer` source variant.
- Radius `6` and radius `51`.
- A radius `0` render immediately before each blur render, used as the no-blur
  baseline for the same engine instance.

The test waits for the RenderEngine fence and then performs a bounded CPU read
of two edge pixels only for the assertion. The production render path is not
changed and the test does not use a CPU/software rendering fallback. A test
fails if `supportsBackgroundBlur()` is false; it does not convert unsupported
blur into a skipped or passing result. The assertion checks that the red/green
boundary becomes a mixed GPU result and differs from the radius-zero baseline,
which avoids assuming one exact kernel value.

The guest build is pinned to the Android 16 r4 source snapshot below. The
`frameworks/native` revision is recorded in the guest manifest lock; the
RenderEngine test file is byte-identical to the saved source snapshot used to
prepare this patch.

```text
source_tag: android-16.0.0_r4
frameworks/native revision: fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103
file: libs/renderengine/tests/RenderEngineTest.cpp
sha256: 97c989084becaaf9d274e30b42c2332198034ddba2d965bd240e7d24134032e9
```

The manifest lock itself is from manifest commit
`15128c9e27cfa599c48d294babd39286ee8f1426`; it records
`refs/tags/android-16.0.0_r4` for this project. The file hash was checked
against the exact revision above and the patch applies cleanly to that source.
The existing AOSP module is `librenderengine_test`; the patch intentionally
leaves its `Android.bp` unchanged.

## Apply and run on the Linux/AOSP builder

Run these steps in the matching AOSP checkout, not in this repository:

```sh
sha256sum libs/renderengine/tests/RenderEngineTest.cpp
patch --dry-run -p1 < /path/to/GuestOS/graphics/probes/renderengine-blur-diagnostic.patch
patch -p1 < /path/to/GuestOS/graphics/probes/renderengine-blur-diagnostic.patch
m librenderengine_test
```

Use the test binary path emitted by the builder. A typical 64-bit device-test
installation is under `/data/nativetest64/librenderengine_test/`; verify the
actual path instead of assuming it:

```sh
adb shell 'find /data/nativetest64 /data/nativetest -type f -name librenderengine_test 2>/dev/null'
adb shell /data/nativetest64/librenderengine_test/librenderengine_test \
  --gtest_filter='HostGpuGanesh/BlurDiagnosticTest.*'
```

Run this only on the matching MeoMeo host-GPU fixture. Record the RenderEngine
startup log and verify it identifies Ganesh GLES backed by the host ANGLE Metal
renderer. A result from a software EGL implementation is not a valid result
for the GPU diagnosis. Keep the existing official tests separate so their
unsupported-blur skip behavior does not mask this strict probe.

The focused filter expands to eight cases: two algorithms, two source types,
and two blur radii. Each case includes a no-blur render before the requested
radius. The expected failure mode for the current candidate is a pure red/green
edge for the blur render; that is useful evidence and is not treated as a
successful GPU result.

## Interpretation

- Radius 6 failing while radius 51 passes isolates the small-radius
  offscreen/crossfade branch.
- Both radii failing for Kawase and DualFilterV2 points to a common Ganesh/GL
  intermediate-surface or sampling problem.
- A color-source failure together with a GraphicBuffer-source failure rules out
  the imported source-buffer path as the only cause.
- A pass here with a runtime SystemUI failure means the next comparison should
  be runtime layer settings, blur region, dataspace, transform, and surface
  dimensions; it does not justify a host presentation or IOSurface patch.

This is a diagnostic patch. It has not been built or run in this checkout, and
it does not claim a fix or a passing result. The parent QA run currently has a
strict official radius-50 failure with a sharp red/green output on the Host
GPU, so the first use of this patch should preserve that evidence and add the
radius/source/algorithm matrix.
