# RenderEngine wrapped-output snapshot diagnostic

Status: create-only diagnostic patch. It is not a product default, not a release
fix, and must not be merged into the canonical guest image without a measured
comparison against the unpatched binary.

## Purpose

The current radius matrix is split by the RenderEngine surface topology:

- radius 6 enters the `< BlurFilter::getMaxCrossFadeRadius()` path, creates a
  separate offscreen surface, and passes all four strict cases;
- radius 51 stays on the wrapped output `AHardwareBuffer` surface and fails all
  four strict cases across Kawase and DualV2, for both color and graphic-buffer
  sources.

This patch changes only the large-radius branch where `activeSurface ==
 dstSurface`. It snapshots the output surface, records a GPU image-to-image copy
into a same-size offscreen `SkSurface` using the original `SkImageInfo`, and uses
the offscreen snapshot as the blur input. The destination canvas, layer
transform, blur rectangle, dataspace, and final output surface are unchanged.

The copy is recorded with `SkCanvas::drawImage(..., SkBlendMode::kSrc)` and
there is no CPU readback, `glFinish`, software renderer, new property, new
flag, or runtime default change.

## Interpretation

Run the existing radius-51 matrix with and without this patch using the same
session and binary fences.

- If radius 51 recovers only with this patch, the wrapped output surface,
  Ganesh snapshot dependency, or AHardwareBuffer/ANGLE import ordering is
  implicated. The patch is a diagnostic isolation, not an accepted workaround.
- If radius 51 still fails, the issue is downstream of the input surface copy,
  such as the blur intermediate or final destination composition.
- Do not infer that `makeTemporaryImage()` itself is the cause from a one-call
  replacement. In this pinned Ganesh checkout, `SkSurface_Ganesh` has no
  `onMakeTemporaryImage()` override; `SkSurface_Base::onMakeTemporaryImage()`
  falls back to `makeImageSnapshot()`.

The patch intentionally leaves the `<10` composition/offscreen path untouched.
It also leaves all non-direct-output large-radius cases untouched.

## Pinned source evidence

Checkout: `/srv/meomeoplayer/aosp-android-16`

Relevant file SHA-256 values from the source snapshot used to author this patch:

- `frameworks/native/libs/renderengine/skia/SkiaRenderEngine.cpp`
  `182f55d7f9d3aa3c67ad26f66b66fe14b3d597d69870bae9497ce274f6911af1`
- `frameworks/native/libs/renderengine/skia/filters/BlurFilter.cpp`
  `728b14c4fc5701d2df40a914823307a0c0ae75efad8b3b83792f83e7479d83e6`
- `frameworks/native/libs/renderengine/skia/compat/GaneshBackendTexture.cpp`
  `26ca23aa76418996e3d120629a0f99d32fe11762c74e173d91fbfbc5fe110403`
- `frameworks/native/libs/renderengine/skia/AutoBackendTexture.cpp`
  `4d9a1e553fb33f88d06dffef248c31bfe68065cfddc27b61a8751f419ffe8203`
- `external/skia/src/gpu/ganesh/surface/SkSurface_Ganesh.h`
  `2118762f2144b20f1040ee13220279d2d930e8690a5c1185ef78d05d126772d0`
- `external/skia/src/gpu/ganesh/surface/SkSurface_Ganesh.cpp`
  `26afc8e8723147edab1ebb8a1532cafa0f640d3ec78df516f559ab8ca53b2acf`
- `external/skia/src/gpu/ganesh/image/SkImage_Ganesh.cpp`
  `6976684930c3bdf4fdf15725b8b6160c7d12764ebfa2f3af940a3958a6efab48`

The patch is anchored to the exact `SkiaRenderEngine.cpp` context above. Apply
only to a throwaway source copy, record the post-apply file hash, and revert it
before any canonical or release build.

## Minimal AOSP build target

`frameworks/native/libs/renderengine/tests/Android.bp:25` defines
`librenderengine_test` as a `cc_test` executable (despite the historical
`lib` prefix). It statically links `librenderengine` and
`librenderengine_mocks`, and `librenderengine` includes
`skia/SkiaRenderEngine.cpp` through the `librenderengine_skia_sources`
filegroup in `frameworks/native/libs/renderengine/Android.bp`.

The test target also links the Android `libEGL` and `libGLESv2` shared
libraries, so `m librenderengine_test` is the smallest target that compiles and
links this patched RenderEngine source into the official RenderEngine test
binary. It does not replace SurfaceFlinger or make the patch active in the
running guest.

For a runtime SurfaceFlinger experiment, the patched static library must be
relinked into the `surfaceflinger` binary. `frameworks/native/services/
surfaceflinger/Android.bp` declares `surfaceflinger` as a `cc_binary` and lists
`librenderengine` in its static libraries. The runtime build target is therefore
`m surfaceflinger` (or the product's normal SurfaceFlinger image target), not
only `librenderengine_test`.

No build or runtime execution was performed by this patch-preparation task.

## Preparation validation

- Patch SHA-256: `99011f9ade214dfe3f431a63f1660bbf5587683dfe57c0006a3cf5d2c571290d`
- `patch --dry-run -p1` succeeded against a temporary copy of the exact remote
  `SkiaRenderEngine.cpp` whose pre-patch SHA-256 is recorded above.
- Patched temporary file SHA-256:
  `be8246c40746e7eccea746b971c198446275fca2dc048ca39112f7b913f85b39`
- No AOSP compile, emulator boot, ADB test, or runtime claim was made.
