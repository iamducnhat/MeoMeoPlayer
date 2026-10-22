# new0041 guest GPU model boundary

Status: **prepared candidate only; backend relink blocked** (23 October 2026).

This candidate adds bounded, opt in guest-facing GPU identity labels at the
gfxstream `rcGetGLString` boundary. It is the narrow implementation needed for
the Device pane's Custom GPU model setting. It does not change the Host GPU
backend, ANGLE/Metal selection, shader path, Vulkan properties, GL version,
extensions, feature bits, formats, precision or numeric limits.

The source patch is
`NativeRuntime/AndroidEngine/patches/new0041-guest-gpu-model.patch`. The
isolated external candidate is
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0041-guest-gpu-model-20261023`.

## Boundary and contract

The only production source boundary is
`hardware/google/gfxstream/host/render_control.cpp`, in the static
`rcGetGLString(EGLenum name, void* buffer, EGLint bufferSize)` function. The
new private header is placed at
`hardware/google/gfxstream/host/include/gfxstream/host/guest_gpu_identity.h`.
The guest's existing two-query length and NUL-terminated response protocol is
preserved through the shared `copyForGLQuery` helper.

The process reads only these explicit environment keys:

* `MEOMEOPLAYER_GUEST_GPU_RENDERER`
* `MEOMEOPLAYER_GUEST_GPU_VENDOR`

Values are captured once per process. Empty or invalid values leave the actual
Host GPU string unchanged. Renderer labels are capped at 255 UTF-8 bytes and
vendor labels at 128 bytes. Validation rejects malformed UTF-8, C0/C1 control
characters, DEL, U+2028 and U+2029; printable Unicode is accepted. Only
`GL_RENDERER` and `GL_VENDOR` are eligible for replacement.

The runtime capability marker is accepted only at the exact path
`lib64/meomeo-gpu-model.json` with this schema and surface:

```json
{
  "schema": "meomeoplayer.gpu-model.v1",
  "backend": "gfxstream",
  "overrides": ["GL_RENDERER", "GL_VENDOR"],
  "library": {
    "path": "lib64/libgfxstream_backend.dylib",
    "sha256": "<sha256 of the signed candidate dylib>"
  }
}
```

The placeholder above is not a usable marker. It must be filled with the hash
of the final signed candidate dylib after a successful relink; no marker or
library was installed by this candidate.

## Bounded verification

The following checks were run in the isolated candidate directory using the
macOS 27 SDK and arm64 target:

* `render_control.cpp` compiled successfully as a real gfxstream translation
  unit with the candidate header include path first.
* `gpu-model-identity-contract-probe` compiled and printed
  `GPU_MODEL_CONTRACT_PASS`. It includes the same shared helper as the real
  translation unit and covers default identity, valid UTF-8 custom renderer
  and vendor labels, malformed/control input, byte limits, and the negative
  required-length/NUL response contract.
* The candidate backend static archive accepted the rebuilt
  `render_control.cpp.o` member. The preserved baseline archive remains at
  `build/archives/libgfxstream_backend_static.baseline0019.a`.
* `patch --dry-run -p1` passed against the canonical engine source tree.
* The project-level exported symbol set for the replaced object is unchanged:
  six `gfxstream::host` symbols in both baseline and candidate, with no
  `guest_gpu_identity` symbol exported from the candidate archive. Raw object
  addresses and libc++ ABI tags differ because the candidate was compiled with
  the macOS 27 SDK; those differences are recorded in
  `build/logs/abi.exports.diff`.
* The macOS static analyzer exited 0. It reported three existing warnings in
  `gfxstream::Optional` and unrelated null-context paths in
  `render_control.cpp`; it reported no warning in the new helper.
* The preserved baseline dylib passed strict ad-hoc code-sign verification.

## Relink status

The full `libgfxstream_backend.dylib` was **not** produced. The saved 0019
link recipe was attempted after replacing only the backend archive member. The
checkout no longer contains the historical `Engine/build/objs` dependency tree;
the first missing inputs are:

```text
android/android-emugl/combined/gfxstream-host/CMakeFiles/gfxstream_backend.dir/render_api.cpp.o
android/android-emugl/combined/gfxstream-host/CMakeFiles/gfxstream_backend.dir/virtio_gpu_gfxstream_renderer.cpp.o
archives/libgfxstream_common_utils.a
archives/libgfxstream_features.a
archives/libgfxstream_host_common.a
archives/libgfxstream_host_tracing.a
archives/libaemu-vkcereal-host-common.a
lib64/libemugl_common.dylib
```

The complete linker output is in
`build/logs/gfxstream-backend-link.0041.log`; it reports 151 missing relative
inputs. The preserved runtime dylib is a baseline reference only. No VM, ADB,
package install, code-signing of a new dylib, guest `glGetString` observation,
or production promotion was performed.
