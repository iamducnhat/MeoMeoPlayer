# new0041 guest GPU model boundary

Status: **final candidate linked and strictly signed with retained GL lineage; final default and Custom guest component validation passed; Ultra and GUI integration pending** (23 October 2026).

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

The guest identity override boundary is
`hardware/google/gfxstream/host/render_control.cpp`, in the static
`rcGetGLString(EGLenum name, void* buffer, EGLint bufferSize)` function. The
final candidate also composes the backend renderer-state adapter described
below; that adapter preserves the canonical renderer lifecycle and is a
separate host integration surface. The new private header is placed at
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

The isolated System0041 QA clone has a marker containing the final signed
candidate hash
`ec156299faf5315b758bdb2effbf3012f20496ef662f9e274d5255213ea83437`.
The marker is scoped to that disposable clone; it has not been installed into
the canonical MeoMeo package or promoted as a production capability marker.
Final guest validation and the paired capability checks remain separate gates.

## Backend renderer-state adapter and bounded link

The isolated candidate now contains a real renderer-state adapter at
`NativeRuntime/AndroidEngine/src/backend_renderer_state.cpp`. It owns the
canonical strong `gfxstream::RendererPtr`, installs the complete real
`ConsumerInterface`, keeps the process-pipe cleanup ordering, and stops the
renderer before releasing the pointer on a waited stop. It does not link QEMU's
host dispatch table or the diagnostic `libandroid-emu-shared.dylib`.

The adapter translation unit compiled with the recorded arm64/macOS 27 command
and passed the static analyzer (the two warnings are in existing AEMU headers).
The strict candidate link uses the verified current0041 backend archive

* `libgfxstream_backend_static.current0041.a`, SHA-256
  `fd926f2e52326e22de176894f5fd1690dfecce00ee08bcba78cc5df923945fa3`;
* `libandroid-emu-support-minimal-v3.a`, SHA-256
  `85d303261c1f84b872eafb11993d3536223f14b221b09205c8dd3313c0bcce0c`,
  which supplies the real GL process-pipe and address-space graphics context
  implementation.

The final retained-lineage signed arm64 dylib is
`build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib`,
6,413,568 bytes, SHA-256
`ec156299faf5315b758bdb2effbf3012f20496ef662f9e274d5255213ea83437`.
Its install name is `@rpath/libgfxstream_backend.dylib` and its only custom
run-path is `@loader_path`. `otool -L`/`otool -l` found no candidate or build
directory path. The strict ad-hoc signature and the RTLD_NOW/dlsym probe pass;
all `@rpath` dependencies must be staged beside it in the destination
`emulator/lib64` directory. The final relocation receipt is
`build/backend-preserved-lineage-0041/receipt.json`.
The adapter owns the canonical `gfxstream::RendererPtr` bridge through
`gfxstream::host::AddressSpaceGraphicsContext`; its source is GPL-2.0-only and
retains the full original license notice.
The link used `-undefined,error` and `-dead_strip`, exports exactly the 27
currently shipped lifecycle/stream symbols, resolves through `RTLD_NOW`, and
passes strict ad-hoc code-sign verification. `stream_renderer_set_service_ops`
remains absent because it is absent from the bootable baseline/current packages.

## GL-source lineage

The final `ec156299` artifact retains the source-backed layers required for the
later diagnostic and state fixes:

* The retained `new0021` GL-server archive is SHA-256
  `441b2321bbfb21e200ca49b61a488e7e7a4a85166de2a9dbb16b23e103c673dd`.
* The retained `new0029` GLES translator archive is SHA-256
  `4b98891595fc771a9fbba92bf1d240eae32a8eca24ac35a6356633597c008075`.

The candidate metadata records both members in `gl_lineage_audit`; the ANGLE
dylibs remain unchanged. The lineage is source-backed, but it does not by
itself establish guest acceptance. The superseded `30f8c48` revision used the
correct gfxstream ASG and produced the default/Ultra component observations,
but it omitted these later layers and cannot be promoted as the final result.

Receipts and logs are under
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0041-guest-gpu-model-20261023/build/backend-preserved-lineage-0041/`.
The final artifact remains candidate-only: the isolated QA marker is scoped to
the disposable System0041 clone, and no canonical package installation or
production promotion has occurred.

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
* The final retained-lineage dylib passed strict ad-hoc code-sign verification,
  relocation inspection, and the RTLD_NOW/dlsym 27-export probe.

## Relink status

The historical saved 0019 link recipe remains a diagnostic record only. It was
missing its original dependency tree. The final retained-lineage strict link
produced the adapter-backed dylib described above using the recovered current0041
archive, verified support archive, and retained GL lineage. The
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

The complete output from the historical recipe is in
`build/logs/gfxstream-backend-link.0041.log`; it reports 151 missing relative
inputs. That missing dependency tree does not describe the final retained-lineage
link. The final DSO has not been installed into the canonical package or
promoted.

## Final guest-validation state

The superseded correct-ASG component observations are retained at
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-053726-9c6c7c26`
and
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-053849-68c3cd88`.
They covered the default profile for 30 seconds and Ultra for 120 seconds.
Ultra reported `Adreno (TM) 850` from `Qualcomm`; the comparison passed with 51
indexed extensions, eleven limits, unchanged EGL configuration, zero GL errors,
and clean exit. Those runs use revision `30f8c48`, which is superseded because
it omitted the retained `new0021`/`new0029` layers.

The first final-lineage attempt at
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-054512-17904bdd`
stopped before boot when the host storage guard found about 1 GiB free. After
storage recovery, the final default retry at
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-054822-a82c996a`
booted and completed its 30-second workload with zero GL errors and clean exit.
The first final Custom attempt stopped at the same host storage guard before GPU
initialization; after storage recovery, the normal 2 GiB guard allowed a Custom
retry to start at 05:52:30. It completed a 30-second workload with zero GL
errors and clean exit, reporting renderer `MeoMeo Custom GPU 2026` and vendor
`MeoMeo QA`. Comparison with the final default passed for all 51 extensions,
eleven limits, and EGL configuration; the receipt is
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/qa/gpu-model-20261023/final0041-custom-comparison.json`.
The final Ultra attempt started at 05:53:54 but stopped at the host storage
guard when free space fell below 1 GiB; no GPU error was recorded and no Ultra
result is accepted. Host GUI application, snapshot behavior, and long-duration
soak remain unverified. The Custom result used an explicit vendor; the
empty-vendor Custom path remains unverified. The System0041 host SDK clone is
staged only and has not been activated; the original host SDK/data remain
untouched.
