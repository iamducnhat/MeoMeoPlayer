# ANGLE Metal read-target refresh candidate 0019

This candidate addresses the observed Host-GPU crash where ANGLE reached `FormatBase::actualAngleFormat()` with a null `RenderTargetMtl::mFormat` member. The source evidence is bounded: LLDB proved the null member dereference and the `+0x30` field access, but did not prove a particular drawable transition or cache invalidation event as the original cause.

The source delta is [new0019-metal-read-target-refresh.patch](new0019-metal-read-target-refresh.patch). It changes only ANGLE's `src/libANGLE/renderer/metal/FrameBufferMtl.mm` in the external candidate. It validates the source color target's format and texture before the blit, resolves the state read attachment after a backbuffer drawable transition, refreshes the implementation cache when necessary, and uses `GL_INVALID_FRAMEBUFFER_OPERATION` for an attached but incomplete source. `GL_NONE` and unattached read buffers retain the existing no-op behavior.

The candidate source is at `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0019-metal-read-target-refresh-9d143502`. The canonical ANGLE checkout remains unchanged (`cb12a2e384d9db3c4103c3acd0332c342c9ac8c28a7eb919d9d40b6eb90276f1`). The patched candidate target is `ae67500f470e35ca6c74661673c3a6f8eb1695fb14e34b70dd50e1f951251b26` and the patch digest is `46e7322989098192698747bfcb67f4c2c91389130e9383985b1c9f8a2940534c`.

## Verification

- Forward patch application to a fresh canonical copy and byte comparison: pass.
- Arm64 macOS 27 translation-unit compile of `FrameBufferMtl.mm`: pass; object `252f3083f7ff97b01882a9fd8aaff4f109daa8a74f264a7d5afb6373889b8a10` (175208 bytes). The two compiler warnings are pre-existing `memcpy` warnings in unrelated surrounding code.
- Focused source regression guard: pass; see `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0019-metal-read-target-refresh-9d143502/build/angle/focused-source-regression.log`.
- Existing inherited gfxstream backend dylib: arm64 and strict code-sign verification pass; no new ANGLE object was linked into it.
- The initial standalone generation was blocked by the missing Chromium build graph. After fetching the public dependencies pinned by this ANGLE revision, Ninja built the actual arm64 `libGLESv2.dylib` target with the macOS 27 SDK. The 13,541,856-byte artifact is `eac649e29a289e82ff899c1c65702f67cdf480757d4c86dba1564255bdd4e3ce`; strict ad-hoc signature verification passes and all 1,932 base exports are retained. This is an ANGLE library build, not a full emulator release rebuild.

The library was tested in a disposable old-guest baseline: Android booted with the Apple M3 Pro ANGLE Metal renderer, ADB screencap returned actual pixels, and a separate authenticated IOSurface client captured sequence 213. The host window was occluded, with zero presented frames, so visible presentation is unverified. The baseline was stopped through the native host control. The combined Android 0.9.2/Root 0.5.2 candidate still requires its fresh 900-second run and functional/visual acceptance. Nothing has been adopted into the primary instance. The exact raw LLDB stdout was not persisted by the prior session; the external crash receipt at `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0019-metal-read-target-refresh-9d143502/build/lldb-evidence-receipt.json` explicitly records that limitation and links the available macOS diagnostic reports.

## Toolchain incident

Creating the isolated compiler wrapper followed a symlink and overwrote the beta Xcode `clang` executable. It was restored using the same-version Apple-signed compiler from the separately installed Xcode. Current bytes and code signatures match that peer, but no pre-incident beta hash exists to prove exact historical restoration. The wrappers are now regular files inside the candidate directory and do not write into `/Applications`. This was an unintended build operation, not a required setup step.
