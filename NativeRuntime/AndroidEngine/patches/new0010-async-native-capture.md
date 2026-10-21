# Default-enabled persistent demand-armed native RGBA capture

This patch enables the gfxstream async path by default for the native
main-display RGBA8 screenshot shape used by MeoMeoPlayer. An unset environment
variable or `MEOMEOPLAYER_ASYNC_CAPTURE=1` enables it; an explicit `0` or any
other non-empty value disables it and selects the existing synchronous
screenshot implementation. `MEOMEOPLAYER_ASYNC_CAPTURE=0` is the rollback
switch for the default policy.

The activation policy is intentionally small and deterministic: the helper
accepts only the empty value and the exact string `1`. This keeps an explicit
`0` rollback available and avoids treating arbitrary strings such as `true` as
a request to enable a capture mode.

The eligibility gate accepts the native display dimensions whether the caller
leaves them zero or materializes them as the exact framebuffer width and
height. This matches the shipped `ScreenshotUtils`/`EmulatorService` path,
which commonly resolves an omitted request to explicit native dimensions
before calling the renderer. Any scale, crop, rotation, layout, background,
or color transform remains on the synchronous path.

The sink owns one persistent `m_onPost` entry and one `ReadbackWorker`
allocation for its lifetime. It arms `doNextReadback()` only after a request
needs a frame, stops submitting reads as soon as a PBO becomes ready, and
reuses the same four PBOs on the next request. A first request, a request
without a completed PBO, or an idle guest therefore falls back to the existing
synchronous path while arming the sink for a later guest post.

The async candidate also preserves the readback type selected for the active
host API. `SELECTED_RENDERER_HOST` can be ANGLE/Metal on macOS, so the
renderer name alone is not proof of desktop OpenGL. The candidate keeps
`GL_UNSIGNED_BYTE` for an OpenGL ES version string and selects
`GL_UNSIGNED_INT_8_8_8_8_REV` only when `GL_VERSION` proves desktop OpenGL.
The previous runtime evidence showed that the REV type on ANGLE produced an
entirely zero RGBA PBO, including alpha, while synchronous RGBA was valid.
Async `glReadPixels` errors now reject that frame and leave the request on the
existing synchronous fallback.

The PBO path now carries explicit cross-context fences. `ColorBufferGl` creates
the producer fence before its context is restored; `ReadbackWorkerGl` waits for
that fence before copying to the private PBO, flushes a copy fence, and
client-waits before mapping on the worker context. If the required sync entry
points or a fence are unavailable, the async path returns `FAIL` and the
existing synchronous screenshot path remains authoritative.

The ready callback only publishes a generation, post sequence, source sequence,
and ready state. The screenshot call flushes and maps an already queued PBO via
the existing `getPixels()` command, then copies into the caller's existing
unary/MMAP buffer. `ReadbackWorker::getPixels()` now reports whether the
worker actually waited, mapped, copied, and unmapped the PBO successfully. The
worker command carries that result back through its completion flag, so a null
map, failed unmap, missing display, or undersized buffer takes the established
synchronous screenshot fallback instead of being accepted as a zero-filled
frame. A failed async consume clears the stale-ready bit and re-arms the
persistent sink for a later guest post. After consuming a ready frame, the sink arms exactly one
future readback; the next post disarms it again when ready, so a client that
goes idle leaves at most one pending frame and does not alternate every other
request through synchronous capture. No public ABI, direct MMAP sharing, ring,
or ACK change is introduced. The async path preserves the same ColorBuffer
byte order as the existing screenshot API. The v3 pixel gate found that an
additional async-only vertical flip inverted the barcode; v4 removes that flip
and its scratch allocation. GL coordinate conventions alone do not establish
the row orientation of the Android texture content. A new dynamic pixel gate
must verify this change before any throughput is accepted.

The public read-pixels and timer-flush callbacks serialize access through the
FrameBuffer lock and check the shutdown boundary. A recorder callback is
invoked under that same lock by the existing post path, so a thread-local
locked-callback scope routes the synchronous recorder read-pixels re-entry to
`getPixelsLocked()` instead of recursively acquiring `m_lock`; ordinary
external reads still acquire the lock. A timer flush never invokes
the internal async callback, because doing so before the readback worker has
primed its four-buffer pipeline could publish an uninitialized PBO as ready;
only `doNextReadback()` can make the internal sink ready. Normal source-PBO
recycling also treats a GL fence as owned ordering state: it deletes a fence
only after `GL_ALREADY_SIGNALED` or `GL_CONDITION_SATISFIED`. A timeout or
`GL_WAIT_FAILED` keeps the fence attached and skips that slot, while teardown
uses a separate bounded cleanup path. A failed copy-fence wait also retains
that fence and the display's copying state, so a later source post cannot
reuse a PBO that the GPU may still be reading. Only a successful wait, an
absent copy fence, or teardown can release that exclusion.

The exported C callbacks also hold a `FrameBufferCallbackLease` across the
complete `getPixels` or `flushReadPipeline` call. Initialization and finalize
share the lease mutex. Finalize has a single owner: the first caller closes
the gate, while a concurrent non-callback caller waits for that owner and a
callback caller returns without mutating the gate. The owner waits for all
in-flight leases and locked operations to leave, marks shutdown, clears the
global pointer, and only then destroys the framebuffer. The operation counter
notifies the same condition variable when an outer `m_lock` scope drains. This
closes the raw `getFB()` to method-call use-after-free window without holding
the lifetime mutex while a callback waits on the FrameBuffer lock or readback
worker.

If a recorder callback requests `FrameBuffer::finalize()` reentrantly from a
leased flush, finalize records a deferred request and returns. The same
deferral applies when a normal locked `doPostCallback` callback requests
finalize before it acquires an exported lease. The lease destructor, or the
outer locked-operation drain in the no-lease case, claims the exact target
pointer and monotonically increasing instance generation. If the callback is
nested inside `postImpl()`, `flushReadPipeline()`, or `setupSubWindow()`, it
waits for that operation's drain before deleting. This prevents teardown from
destroying the `Impl` while the caller still owns `m_lock`. It only proceeds
when the claimed pointer and generation still match, so a delayed destructor
cannot delete an ABA-reused singleton. The stopped-state publication also
occurs before the lifetime gate is reopened, so a new initialize cannot have
its ready state overwritten by the previous finalize.

`RendererImpl::getScreenshot()` uses the new static
`FrameBuffer::getScreenshotFromCurrent()` handoff. The method acquires the
same lifetime lease at the global pointer lookup and keeps it across the whole
member call, including the async path's temporary `m_lock` release. A missing
or finalizing framebuffer returns the existing `-1` failure shape with zeroed
output sizes. Cropped, scaled, rotated, laid-out, background-blended, and
color-transformed screenshots still use the established synchronous path.

The first successful async consume emits one `INFO` capability proof, and an
aggregated `INFO` record is emitted every 240 successful consumes. Those
records report successful consumes, synchronous fallbacks, allocated sink
generations, the active generation, and the measured source age. Per-frame
state remains DEBUG-only, so the proof does not add a log call to every GPU
post.

Recording callback ownership is preserved. If a recorder already owns the
display, the async path falls back. If a recorder is installed while the
internal sink is present, the sink is removed and its tracked PBO display is
deleted before the recorder is registered. Resize and teardown use the same
generation and ownership boundary.

## Validation boundary

This source candidate has been restored from the exact recorded preimages for
all eight affected files: the persistent FrameBuffer handoff, the gfxstream
readback worker, `ColorBufferGl`'s capability-aware type/fence boundary, and
the common `ReadbackWorker` result contract. The eight-file replacement patch
applies cleanly and reproduces all eight current candidate hashes; the patch
passes `git diff --check`. The isolated
native object compile and runtime validation are intentionally pending parent
coordination; no installed engine was mutated. The zero-frame runtime result
is therefore still a rejected validation state until the new candidate is
compiled and the same-frame async RGBA bytes are inspected. Runtime validation
must cover
repeated MMAP captures, source age and sequence monotonicity, top-down barcode
orientation, static/idle frames, re-arm after consume, concurrent timer
flush, resize, recorder handoff, screenshot/finalize concurrency, and
teardown.

The rejected one-shot implementation remains preserved in
`new0010-async-native-capture-rejected-one-shot.patch` and its matching
provenance/documentation files. The previous all-zero candidate is preserved
under the performance-validation `rejected-zero-frame-candidate` directory;
its throughput numbers must not be used as a speedup claim.
