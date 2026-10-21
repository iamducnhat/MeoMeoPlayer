# Opt-in Host-GPU IOSurface transport

This patch adds the first bounded display transport for the macOS Host GLES
path. When the runtime supplies a non-empty
`MEOMEOPLAYER_IOSURFACE_SERVICE`, gfxstream creates three ANGLE
IOSurface-backed EGL pbuffers. A demanded guest post performs one
`glBlitFramebuffer` from the active `ColorBufferGl` FBO into a reserved
IOSurface slot. The producer creates an `EGLSyncKHR`, flushes it, and a worker
publishes the IOSurface Mach send right only after a non-blocking fence poll
reports completion.

The display path does not call `glReadPixels`, map a PBO, lock an IOSurface, or
copy pixel bytes through CPU memory. This is GPU-copy transport rather than
mathematical zero-copy: one GPU blit is required because the current
ColorBuffer storage is not itself a host-exportable Metal IOSurface.

The normal screenshot, recorder, and callback paths remain intact. The new
transport is demand-armed by the host service and is absent when the service
environment variable is empty. Initialization fails closed if the ANGLE
IOSurface client-buffer extension, matching EGL configuration, or Mach service
is unavailable; it does not switch the renderer to software.

## Ownership and backpressure

The producer owns exactly three slots and caps resident IOSurface allocation at
128 MiB, with dimensions limited to 8192 by 8192. A request reserves one free
slot. A successful producer blit leaves the slot in flight until its EGL fence
signals and the server publishes the surface. The host must ACK with the exact
slot, stable generation, sequence, and authenticated peer PID only after its
Metal command buffer has finished using the surface.

Resize recreates only the reserved free/producing slot. A surface already
leased to Metal stays alive at its old dimensions until ACK; subsequent
requests migrate the three slots one at a time. There is no unbounded retired
surface list.

A pending request has a bounded deadline. A fence timeout or `EGL_FALSE`
replies `NO_FRAME` once and quarantines the slot while retaining its fence.
The slot returns to `Free` only after a later fence poll confirms completion.
This deliberately fails closed instead of risking a GPU write into a surface
that the consumer still owns. If all slots are leased or quarantined, new
requests receive `NO_FRAME`; no lease is recycled on a client timeout.

When the producer is torn down, the worker stops accepting requests and drains
every remaining EGL fence with `EGL_FOREVER_KHR` before destroying sync objects,
pbuffers, and IOSurfaces. This keeps destruction from implicitly recycling a
surface while the GPU may still be writing it.

## Format and context details

`ColorBufferGl::blitToSurface` saves and restores the caller's EGL
draw/read surfaces, read/draw FBOs, read/draw buffers, and scissor state. It
requires an EGL configuration compatible with the active context and an
ANGLE IOSurface client-buffer target. The current candidate publishes BGRA
metadata with the actual IOSurface bytes-per-row. The implementation is
intentionally limited to the main, untransformed color buffer; it does not
claim to handle YUV, crops, rotation, layout composition, or arbitrary
post-processing.

The transport sends an IOSurface Mach send right and value metadata. It does
not send an IOSurface ID. The copied C transport source and header retain the
exact runtime API hashes supplied by the host runtime. A small
`MeoMeoSurfaceTransport.h` compatibility wrapper keeps the C file's historical
mixed-case include working on the case-sensitive source checkout.

The opt-in producer emits a capability record on the first successful publish
and every 240 successful publishes. It reports GPU copies and bytes, fence
timeouts/failures, all-slots-leased skips, resident IOSurface bytes, and
`cpu_readback_bytes=0`. These are producer counters and are not an end-to-end
FPS claim.

## Validation

The patch was generated incrementally from the frozen v6/new0010 candidate
preimages in `/tmp/meomeo-v6-preimage` and leaves
`new0010-async-native-capture` unchanged. A clean temporary reconstruction
passed `git apply --check`, `git apply --whitespace=error --check`, and hash
reproduction for every modified and new file.

The three C++ translation units (`frame_buffer.cpp`,
`gl/color_buffer_gl.cpp`, and `meomeo_iosurface_capture.cpp`) compiled as
arm64 with the existing GLES-enabled incremental flags, including
`-Wall -Wextra -Werror`. The exact transport C source passed an arm64 macOS
clang syntax check with `-Wall -Wextra -Werror`.

The first default-SDK incremental attempt did not reach source compilation
because CMake regeneration selected an Xcode beta SDK and the toolchain
reported Android SDK 13.3 unavailable. Repeating the build with
`DEVELOPER_DIR=/Applications/Xcode.app` and the MacOSX 26.5 SDK succeeded.
The final forced incremental run rebuilt the new C and C++ units with
`ninja -v -j2`, produced the static archive, and linked
`lib64/libgfxstream_backend.dylib`; every command exited 0. The linker emitted
existing FFmpeg deployment-version warnings, with no link errors. A final
combined target check then reported no work and exited 0.

The machine-readable source freeze, build receipt, and command logs are kept
beside this document:

- `new0011-iosurface-transport-source-freeze.json`
- `new0011-iosurface-transport-build-receipt.json`
- `new0011-iosurface-transport-static-build.log`
- `new0011-iosurface-transport-link-build.log`

The built backend was not installed or launched by this subtask. Parent-
controlled validation still needs an engine-integrated request/lease/ACK
pixel gate, format/orientation checks, resize and teardown tests, a Metal
consumer soak, and a long GPU runtime measurement before any throughput or
240 FPS result is accepted.
