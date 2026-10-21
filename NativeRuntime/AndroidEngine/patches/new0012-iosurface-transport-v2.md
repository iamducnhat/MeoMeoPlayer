# new0012 IOSurface transport v2

This is an incremental source delta over the frozen `new0011-iosurface-transport` v1 candidate. It fixes the runtime v1 failure where the native ANGLE IOSurface extension existed but the gfxstream EGL translator hid it and had no client-buffer pbuffer bridge.

- Patch: `new0012-iosurface-transport-v2.patch`
- Patch SHA-256: `e35e294c2ef217e017b4afc2b8dcf02d60382b6015dcd425d8cd1b6b0ad9ce0f`
- Affected source files: `17`
- Provenance: `new0012-iosurface-transport-v2.provenance.json`
- Build receipt: `new0012-iosurface-transport-v2-build-receipt.json`
- Source freeze: `new0012-iosurface-transport-v2-source-freeze.json`

## Engine changes

- Dispatches `eglCreatePbufferFromClientBuffer` through the translator while preserving translator handle ownership.
- Queries native ANGLE extension support and advertises only `EGL_ANGLE_iosurface_client_buffer` when the native display really has it.
- Propagates `EGL_BIND_TO_TEXTURE_TARGET_ANGLE` into translator config validation and accepts the rectangle texture target needed by the IOSurface pbuffer.
- Logs native EGL error and requested pbuffer dimensions/attributes when creation fails.
- Carries v2 session/request identity through the bounded IOSurface lease state, including safe authenticated ABANDON handling; fences are still retained until GPU completion.

## Verification

`git apply --check` and apply passed against the reconstructed v1 candidate, with all 17 patched files matching the live source byte-for-byte. The arm64 SDK 26.5 incremental backend build completed successfully; the recorded final check is a no-op (`ninja: no work to do`).

The engine is not installed or launched by this handoff. Parent runtime validation must still confirm a real IOSurface frame, reconnect first-frame behavior, ACK/ABANDON lifetime, pixel/orientation correctness, and long Host-GPU soak.
