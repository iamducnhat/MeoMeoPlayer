# GPU0045 context-lock-order candidate

GPU0045 addresses the Host GLES deadlock observed in the preserved rotation and
wheel trace.  The failing order was `FrameBuffer::Impl::m_lock` followed by the
EmulationGl context-structure write lock while a render thread held the read
lock and then waited for `m_lock`.  The candidate acquires the context-structure
write lock first and calls `EmulationGl`'s `*Locked` helpers while the
FrameBuffer state locks are held.

The patch also closes the teardown lifetime window.  Each of the four context
lifecycle entry points acquires the existing `FrameBufferCallbackLease` before
reading `m_emulationGl`; the lease remains alive until the complete context
write scope has unlocked.  The lease rejects calls after global finalization
starts.  `m_emulationGlOperationLock` serializes pointer handoff with the
context read/write lock, and the destructor waits for the context write lock
before resetting `m_emulationGl`.  Read-side lock/unlock pairing remains intact
when shutdown races a render-thread reader.

The candidate changes Host GLES lock/lifetime behavior only.  It does not add a
software-rendering fallback or change the display transport.

The lifetime proof is bounded to the four public context wrappers and the
`Impl` lifecycle scopes they enter.  Other raw `FrameBuffer::Impl*` callers and
unrelated FrameBuffer methods still rely on the existing shutdown invariant:
`RendererImpl::stop()` joins render threads before `FrameBuffer::finalize()`
destroys the global object.  The operation gate is not a universal lifetime
proof for arbitrary callers.  Render-thread read lock/unlock pairing remains
valid during a shutdown race, and the final teardown fence waits for those
readers before resetting `m_emulationGl`.

## Reproduce the source overlay

Use the GPU0043-prepared gfxstream source lineage, whose upstream base is
`04d0287b04f72d908c621a919fa2ea5c563b1a66` and which retains the preceding
Host GLES/IOSurface and callback-lifetime preparation.  GPU0045 is not a
standalone patch for a clean checkout.  A clean upstream tree at that commit
does not have the required preimages and must not be described as a valid
input.  The exact required preimages are recorded in the provenance file:

| file | required preimage SHA-256 |
| --- | --- |
| `host/frame_buffer.cpp` | `7336a51159be3cd52e24f34448734773163517018620c735322410237cc8d119` |
| `host/gl/emulation_gl.cpp` | `5000607f991d37c591931dee317169e4fd92385ff973d8872eca3dd74eeda240` |
| `host/gl/emulation_gl.h` | `050eb680d9e9bfbc0ddf41f98dba06c8e55ceee544cc8a848cd6fa64f06a9443` |

Only after the preceding lineage has been prepared should the derivation be
run:

```sh
python3 NativeRuntime/AndroidEngine/patches/new0045-context-lock-order/derive-gpu0045-context-lock-order.py \
  --source "$GFXSTREAM_ROOT" \
  --out "$GPU0045_OUT"
python3 NativeRuntime/AndroidEngine/patches/new0045-context-lock-order/test_gpu0045_context_lock_order.py \
  --source "$GFXSTREAM_ROOT" \
  --candidate "$GPU0045_OUT"
```

The output is disposable and contains the three source overlays, a unified
patch, and provenance.  The derivation script requires both paths so it does
not embed a developer machine path or silently select another checkout.  The
static check is the gate that rejects a source whose preimage hashes do not
match this prepared lineage.

## Verification recorded for this candidate

The static test derives all three overlays again, checks the canonical source
hashes and candidate hashes, verifies the unified patch byte-for-byte, rejects
software-rendering additions, checks the callback lease and teardown fence,
and confirms that the repository candidate directory contains no binary
artifacts.

The generated `frame_buffer.cpp` and `emulation_gl.cpp` were also compiled
separately with the existing AEMU `xcrun clang++` compile-command records from
the GPU0045 candidate checkout.  Both translation units completed with exit
status 0 after the overlay header was selected.  No resulting object or
library is checked in here.

This directory is a source derivation and static audit record. Its generated
provenance does not change retrospectively when a runtime test is completed.
The later full backend build, installation and bounded runtime campaign are
recorded separately in
[GPU0045-20261026-QA.md](../../../../Documentation/GPU0045-20261026-QA.md).
That campaign passed the documented rotation, pointer, wheel, Store, root and
twenty-minute workload checks with known context-cleanup diagnostics. Its
normal transport remained MMAP; native IOSurface promotion and universal
stability are not established by that result.
