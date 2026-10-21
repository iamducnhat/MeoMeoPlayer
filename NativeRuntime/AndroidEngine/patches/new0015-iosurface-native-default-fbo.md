# new0015 native ANGLE IOSurface default framebuffer

This is an incremental engineering delta after the IOSurface transport/config/worker-context work. It addresses the first raw-frame gate: the private phase-04 producer IOSurface was 1600x900 BGRA with all 5,760,000 bytes zero before host Metal import, while the guest ADB screenshot was non-black. The source trace showed gfxstream's GLES translator mapping client `glBindFramebuffer(..., 0)` to its private emulated renderbuffer FBO even when ANGLE's IOSurface pbuffer was current.

The delta marks only `EGL_IOSURFACE_ANGLE` client-buffer pbuffers as native-default surfaces. `eglMakeCurrent` skips translator-side pbuffer FBO initialization only when both draw and read surfaces carry that marker. `getDefaultFBOGlobalName()` returns native name 0 in that mode, and GLES 3 `glDrawBuffers`/`glReadBuffer` preserve `GL_BACK`/`GL_NONE` for ANGLE. Ordinary pbuffers and other client-buffer types retain the existing emulation path. `ColorBufferGl::restoreState` also switches back to the saved EGL surfaces before replaying the old GL buffer enums, so an emulated `GL_COLOR_ATTACHMENT0` state is never applied while the native IOSurface default framebuffer is current.

## Build

- backend: `767dabaa88fd92422c22c2783d61fc2ab0f2b23117ef10762f6e04c019cae6b1`
- command: `DEVELOPER_DIR=/Applications/Xcode.app ninja -C build/objs -j2 lib64/libgfxstream_backend.dylib`
- exit status: `0`
- SDK: macOS 26.5, Xcode 26.6, arm64
- patch dry-run and byte-compare against the reconstructed v5 preimage: pass

The subtask did not install or launch the backend. The private runtime phase-05 pixel gate is therefore still pending. The patch deliberately leaves software-rendering fallback disabled and records zero CPU pixel readback in the transport path.

Artifacts:

- `NativeRuntime/AndroidEngine/patches/new0015-iosurface-native-default-fbo.patch`
- `NativeRuntime/AndroidEngine/patches/new0015-iosurface-native-default-fbo-source-freeze.json`
- `NativeRuntime/AndroidEngine/patches/new0015-iosurface-native-default-fbo-build-receipt.json`
- `NativeRuntime/AndroidEngine/patches/new0015-iosurface-native-default-fbo-v2-build.log`
