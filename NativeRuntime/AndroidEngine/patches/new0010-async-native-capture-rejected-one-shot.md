# Candidate: opt-in async native RGBA capture

This candidate is deliberately disabled unless the engine process has
`MEOMEOPLAYER_ASYNC_CAPTURE=1`. It changes only the gfxstream
`FrameBuffer::Impl` screenshot path. The public unary screenshot/MMAP protocol,
Swift copy, and frame ACK remain unchanged.

The fast path is eligible only for the main display (`displayId == 0`) when
the request is native RGBA8 with no requested size, rotation, crop, display
layout, color transform, or screen background. Every other request stays on
the existing synchronous `getColorBufferScreenshot` implementation.

For one eligible request the sink temporarily owns the otherwise-unused
`m_onPost` slot. If a recording callback already owns that slot, the candidate
does not replace it and falls back synchronously. The sink queues one
`ReadbackWorker::doNextReadback` PBO operation from `postImplSync`, then calls
`flushPipeline` and `getPixels` on the readback context. This keeps the CPU map
and copy off the render caller and also works when the guest is idle; it does
not synthesize four repaint passes. The slot and PBO tracking are removed as
soon as the request completes or fails.

The request stores a generation, dimensions, source frame counter, and PBO
sequence. A display resize cancels the request before a readback is scheduled.
Teardown marks pending requests cancelled. Diagnostic lines include the
selected mode, source frame, readback sequence, zero-age assumption for the
one-shot source, dropped-request count, and fallback reason.

## Source provenance

The patch is based on the exact gfxstream worktree preimage recorded in
`new0010-async-native-capture.provenance.json`, including the already-present
ColorBuffer lifetime/refcount diagnostic changes. It must be applied after
those existing source changes; it is not a replacement for them.

## Validation boundary

The patch is a candidate until the pinned macOS arm64 gfxstream object and
engine link are rebuilt, then the opt-in runtime path is exercised with a
native RGBA screenshot while the recording callback is both absent and owned
by the recorder. The candidate does not claim a 240 FPS end-to-end display
rate, zero-copy IOSurface/Metal export, or support for transformed/cropped
screenshots.
