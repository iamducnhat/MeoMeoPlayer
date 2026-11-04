# MeoMeoPlayer IOSurface composed freeze (new0011 through new0015)

- Source root: `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/source/hardware/google/gfxstream`
- Source union: **27 files**
- Current backend: `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/build/objs/lib64/libgfxstream_backend.dylib`
  - SHA-256: `767dabaa88fd92422c22c2783d61fc2ab0f2b23117ef10762f6e04c019cae6b1`
  - size: `16438128` bytes
- Static archive: `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/build/objs/archives/libgfxstream_backend_static.a`
  - SHA-256: `9f03cfc97a9908efa07799faf88fb75fd055fa8e4d3881dfda8ab7f30dd6935b`
  - size: `32119800` bytes
- Build log: `/Users/nguyenducnhat/Documents/ChatGPT/AndroidEmulator/NativeRuntime/AndroidEngine/patches/new0015-iosurface-native-default-fbo-v2-build.log`
  - SHA-256: `c2d4f9b63772578078183ac330cb867a626366de7d914d803c965291a5eb7e13`
- Toolchain: arm64, Xcode 26.6, macOS SDK 26.5, Ninja `-j2`, incremental, no install/launch.

## Artifacts

- Full source freeze: `/Users/nguyenducnhat/Documents/ChatGPT/AndroidEmulator/NativeRuntime/AndroidEngine/patches/new0015-iosurface-composed-source-freeze.json`
- Full composed build receipt: `/Users/nguyenducnhat/Documents/ChatGPT/AndroidEmulator/NativeRuntime/AndroidEngine/patches/new0015-iosurface-composed-build-receipt.json`
- Full composed provenance: `/Users/nguyenducnhat/Documents/ChatGPT/AndroidEmulator/NativeRuntime/AndroidEngine/patches/new0015-iosurface-composed.provenance.json`
- Worker-context delta: `/Users/nguyenducnhat/Documents/ChatGPT/AndroidEmulator/NativeRuntime/AndroidEngine/patches/new0014b-iosurface-worker-context.patch`

## Chain

The freeze records `new0011`, `new0012`, `new0013`, `new0014`, the generated `new0014b` worker-context delta, and `new0015`. The `new0014b` patch is real: it was generated from the exact `new0014`-applied v4 capture source, applied in a fresh temporary tree, and byte-compared to the current 51,839-byte capture source (`b51df60a5a9548b460b3ffdf27ae33d484594cda4f27e68911ac9a36a52b8b1c`).

The five-file `new0015` native-default-FBO patch remains unchanged. It maps IOSurface client-buffer pbuffers to ANGLE's native default framebuffer semantics, preserves `GL_BACK`/`GL_NONE`, and restores the EGL surface before replaying saved GL state. The current native pixel gate is therefore bound to the backend `767dabaa88fd92422c22c2783d61fc2ab0f2b23117ef10762f6e04c019cae6b1`.

## Runtime evidence boundary

The parent functional gate accepted nonzero native pixels, a correct Metal window, held-surface immutability while later frames advanced, recording, crash adoption, and reconnect/expose. This is a private candidate evidence set. It does not authorize canonical installation, claim 240 FPS, or claim mathematical zero-copy: the display path still performs one GPU blit from the guest ColorBuffer into the IOSurface-backed pbuffer.

Rotation control at `user_rotation=1` produced a sideways frame while `rotation=0` was accepted. Keep this as a separate control/orientation follow-up; do not alter the transport or claim it is fixed without a matched legacy comparison.
