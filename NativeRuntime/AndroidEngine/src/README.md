# Candidate backend renderer-state adapter

`backend_renderer_state.cpp` is a candidate-only extraction of the renderer
state bridge from AOSP Emulator's `android/opengles.cpp`. It is intended to
replace the QEMU host OpenGLES translation unit when composing the
gfxstream backend candidate. The adapter owns the process-local strong
`gfxstream::RendererPtr`, exposes the real `android_getOpenglesRenderer`,
`android_setOpenglesRenderer`, and `android_stopOpenglesRenderer` boundary,
and installs the complete `ConsumerInterface` used by
`gfxstream::host::AddressSpaceGraphicsContext`. The backend uses its existing gfxstream ASG provider; the AEMU/QEMU ASG implementation requires console-agent initialization and is not used here.

The nine per-consumer callbacks call the corresponding real `Renderer`
methods. The global preload callback preserves the upstream ordering:
`forEachProcessPipeIdRunAndErase`, direct `cleanupProcGLObjects` calls, then
`waitForProcessCleanup`. A waited stop calls `Renderer::stop(true)` before
releasing the strong pointer. The host-loader stop hook is intentionally
absent because the adapter is linked inside the backend and does not run
QEMU's dynamic-library startup path.

This file must remain under the upstream GPL version 2 licensing boundary.
It must be compiled only against the current Engine/source headers and the
verified current0041 gfxstream archive. It must not be used to claim a full
Android host build or a runtime result until strict linking and paired guest
tests pass. The candidate does not provide `stream_renderer_set_service_ops`;
the shipped ABI observed in the bootable backends is the 24 stream APIs plus
the three renderer lifecycle/factory exports.
