# GPU0046: empty framebuffer invalidation safety on the prepared GPU0045 tree

GPU0046 is a candidate-only gfxstream source patch for the Vinhomes Resident
freeze reproduced on HostGPU0045. It is derived from the prepared GPU0045
working-tree preimage, not from a clean upstream checkout. The prepared
preimage already contains the native-default-framebuffer handling in
`glDrawBuffers` and `glReadBuffer`; GPU0046 preserves those branches byte for
byte and changes only the shared invalidation helper and the two invalidation
entry points.

## Diagnosis

The controlled LLDB capture at
`QA/resident-freeze-20261029/native-ab/lldb-invalidate.txt` stopped the engine
on the libc++ hardening assertion `vector[] index out of bounds` while in
`glInvalidateFramebuffer` (`gles_v30_imp.cpp`). The failing operation is an
index into an empty `std::vector<GLenum>` after the guest calls framebuffer
invalidation with `numAttachments == 0`.

The patch rejects a negative attachment count with `GL_INVALID_VALUE` before
vector construction, which follows the GLES contract. Both invalidation entry
points return a valid no-op for a zero attachment count. The sub-framebuffer
entry point validates negative width or height before that no-op, so a zero
attachment count does not hide a dimension error. Positive-count color
attachment validation, emulated attachment translation, and dispatcher order
remain in place; positive dispatch uses `vector::data()` after the positive
count guard.

The earlier IOSurface A/B observation recorded with the same Resident
reproduction had no capture cycles and no Python frame fallback while the
splash remained stuck. That observation is retained as evidence that
continuous mmap/readback is not required to trigger this failure. GPU0046 does
not touch the readback or presentation path.

## Prepared source contract

- Authoritative recovery repository:
  `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/source-recovery-20261022`
- Gfxstream source used as the input:
  `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/source/hardware/google/gfxstream`
- Upstream source commit under the prepared working tree:
  `04d0287b04f72d908c621a919fa2ea5c563b1a66`
- Required prepared preimage SHA-256:
  `c2a6619d203606f0b7467ed36b69b1f1afb247d95009406dd85993b114e9fca4`
- Postimage SHA-256:
  `8eb64f72fa36f3ee03593b8d2b22fb7020f5d05136cd92fc84c5fb5b7537614c`
- Patch SHA-256:
  `b21b6ea1e6e975844f3d455f46ceceb52484d69b2b802ee2d368b5b595fefb76`

A clean checkout at commit `04d0287b...` is not a valid input for this
candidate because it lacks the prepared native-default-framebuffer changes.
The deriver verifies the complete prepared preimage hash before writing any
output and refuses the clean upstream file.

## Deriving the source overlay

```sh
python3 NativeRuntime/AndroidEngine/patches/new0046-empty-invalidation/deriver/derive_new0046.py \
  --source "$GFXSTREAM_ROOT" \
  --out "$GPU0046_OUT"
```

The deriver writes a disposable source overlay and patch to the selected
candidate output. It never edits the source checkout. The external overlay
that the builder must consume is:

`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0046-empty-invalidation-20261029/source-overlay/hardware/google/gfxstream/host/gl/glestranslator/gles_v2/gles_v30_imp.cpp`

The previous GPU0046 binary build was produced from the wrong clean preimage
and must not be reused for this corrected prepared overlay. Rebuild the
corrected source before installation or runtime QA.

## Verification

Run the bounded regression harness from this directory:

```sh
python3 NativeRuntime/AndroidEngine/patches/new0046-empty-invalidation/regression-tests/test_new0046_empty_invalidation.py
```

The harness checks the prepared preimage, exact postimage and patch hashes,
confirms that the native-default-framebuffer branches are preserved, verifies
forward and reverse patch application in an isolated fixture, then extracts
the exact helper and both patched public functions from the candidate source
and compiles/runs them with small GLES/context/dispatcher shims. The extracted
function test covers invalid target precedence, negative and zero counts,
negative sub-framebuffer dimensions with zero count, positive attachment
translation, and positive dispatcher calls.

The extracted-function harness is a focused source regression guard. It is not
a full native engine build, APK probe, VM launch, ADB validation, or Resident
soak. Those gates remain parent/build-agent responsibilities.

GPU0046 does not change the Host GPU backend, software-rendering policy,
IOSurface/readback, lock order, or ANGLE configuration.

The later corrected backend build, installation, Android API probe and bounded
runtime campaign are recorded separately in
[GPU0046-Vinhomes-Resident-QA.md](../../../../Documentation/GPU0046-Vinhomes-Resident-QA.md).
The generated source provenance retains its original preparation-stage status;
the later runtime result does not retrospectively rewrite that record.
