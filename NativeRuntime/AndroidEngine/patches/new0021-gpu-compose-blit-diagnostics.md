# Hardware GPU composition diagnostics candidate 0021

Candidate 0021 is a disposable, opt-in diagnostic layer for the native
IOSurface presentation path. It is derived from the exact managed ANGLE 0020
candidate and replaces two host libraries in a copied package:

- `emulator/lib64/gles_angle/libGLESv2.dylib`
- `emulator/lib64/libgfxstream_backend.dylib`

The source patch is
[`new0021-gpu-compose-blit-diagnostics.patch`](new0021-gpu-compose-blit-diagnostics.patch).
The package derivation boundary is
[`Scripts/derive-gpu-compose-0021-candidate-system.py`](../../../Scripts/derive-gpu-compose-0021-candidate-system.py),
with focused tests in
[`Tests/ManagedSystemPackaging/test_derive_gpu_compose_0021_candidate_system.py`](../../../Tests/ManagedSystemPackaging/test_derive_gpu_compose_0021_candidate_system.py).

## Why this candidate exists

The real 0020 post-Quick-Settings capture showed a composed SurfaceFlinger
client target while both the ADB screenshot and the authenticated native
capture still showed the Home surface. The same run recorded
`IOSurface GPU blit failed: 0x506` between the published frame samples. The
live display dump identified an `RGBA8888` (`format=1`) 1600 by 900 native
window and framebuffer, so the evidence does not support an FP16 target
toggle as the next diagnostic.

That evidence separates two observations from the remaining question:

1. SurfaceFlinger selected a client-composition buffer for the shade.
2. The host presentation path did not deliver the expected composed pixels.

It does not yet prove whether the `0x506` originates in the gfxstream default
framebuffer contract, the ANGLE read-target resolution, or a later presentation
step. Candidate 0021 records those boundaries so the next run can distinguish
them without changing the rendering algorithm.

## Instrumentation boundary

When the candidate process has `MEOMEOPLAYER_GPU_DIAGNOSTICS=1`, the host
renderer emits a rate-limited aggregate line containing:

- compositor entry, target FBO completeness, device/client layer counts, and
  missing/non-GL layers;
- texture-draw entry, invalid mode/blend counts, and observed GL errors;
- IOSurface blit entrypoint/context/source and destination FBO outcomes,
  implementation read format/type, source gfxstream format/internal format,
  fence failures, successful blits, and `0x506` counts;
- the composition target ColorBuffer handle and the blit source ColorBuffer
  handle/FBO/texture IDs, allowing the client-target handle to be compared with
  the output ColorBuffer handle in the same trace;
- ANGLE read-buffer selection, drawable/attachment/target failures, and the
  source Metal pixel format used by the color blit.

The diagnostics add no `glReadPixels`, CPU pixel mapping, `glFinish`, new GPU
wait, software renderer fallback, framebuffer bind, draw, or format-selection
operation. Existing exceptional behavior in the pre-existing transport code
is left unchanged. The environment variable is opt-in; it is not a production
enablement switch.

## Provenance and acceptance state

The derivation script requires the input package to carry the unaccepted
`derived_angle_0020_layer`, validates both external arm64/macOS 27 receipts,
checks existing ad-hoc signatures and SHA-256 values, and copies only the two
named host libraries plus their receipts and delta record. The guest
provenance and every other baseline inventory entry must remain byte-identical.

The candidate layer is always written with:

```json
{
  "candidate_only": true,
  "host_gpu_required": true,
  "software_rendering_fallback": false,
  "production_rollout_accepted": false
}
```

At the time of this document, no external 0021 library receipts, build result,
native runtime launch, Quick Settings pixel pass, or 900-second soak exists.
The script and its unit tests are ready for those receipts, but they do not
turn a prepared candidate into a successful runtime result. A normal blur
configuration must remain enabled for the subsequent comparison.

## Verification performed here

- `patch --dry-run -p1` applies the diagnostic patch to clean copies of the
  exact source files.
- The three modified gfxstream translation units compile with the existing
  arm64 host command line used by the 0018r1 renderer build.
- The modified ANGLE `FrameBufferMtl.mm` translation unit compiles with the
  exact 0020 arm64/macOS 27 Ninja graph in a copy-on-write candidate source
  tree.
- `python3 -m py_compile Scripts/derive-gpu-compose-0021-candidate-system.py`
  passes.
- `python3 -m unittest -v
  Tests.ManagedSystemPackaging.test_derive_gpu_compose_0021_candidate_system`
  passes five tests, including derivation, missing receipt, artifact digest,
  software-fallback, and accepted-parent rejection cases.

These checks validate the source patch shape and create-only packaging guard.
They are not a native Metal build, a GPU runtime pass, a visual acceptance
result, or permission to adopt the candidate.
