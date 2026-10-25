# GPU0043 process-scoped guest GPU identity

Status: **prepared candidate only**. The patch is staged for review and has
not been applied to the canonical gfxstream checkout, built into a native
library, installed, or accepted at runtime.

## Scope

`new0043-process-scoped-gpu-model.patch` changes the host gfxstream GL string
boundary in `hardware/google/gfxstream/host/render_control.cpp`. A configured
renderer/vendor pair can be selected for an explicitly validated Android
package list while unlisted processes continue to observe the real Host GPU
identity. The candidate does not change Host GPU acceleration, ANGLE Metal,
Vulkan physical-device properties, GL version, extensions, limits, formats, or
feature flags. It is a process identity experiment, not complete device-model
emulation.

The source pin is gfxstream commit
`04d0287b04f72d908c621a919fa2ea5c563b1a66`. The patch SHA-256 is
`e79ab19a87fedf154c8b132be5e3aab21b2adbed6bef6a8a9d86518fdec11e5c`.
Per-file preimage and postimage hashes are recorded in the adjacent
`new0043-process-scoped-gpu-model.provenance.json`; the postimages are
`5a511d076ddddef1f5ed98bfe11490dc8f28daa8d863a972d2e295be900d36ff` for the
identity header and
`ce0fe8b1801d68ee210806f449857d5cdd9450ee86fe5c95fb2eb2623f4e3a59` for
`render_control.cpp`.

## Selection contract

The candidate reads the following explicit environment values once when the
registry is initialized:

* `MEOMEOPLAYER_GUEST_GPU_IDENTITY_SCOPE=android-package-list`
* `MEOMEOPLAYER_GUEST_GPU_RENDERER`
* `MEOMEOPLAYER_GUEST_GPU_VENDOR`
* `MEOMEOPLAYER_GUEST_GPU_TARGET_PACKAGES`

Targets are colon-separated, strictly lexicographically sorted, limited to 32
valid Android base package names and 4096 UTF-8 bytes. Matching is exact after
normalizing at most one validated `:service` suffix from the guest process
name. Empty, malformed, duplicate, unsorted, wildcard, overlong, unknown, or
invalid configuration fails closed to Automatic. A nonzero, non-`UINT64_MAX`
PUID is only an identity fence; it is never interpreted as a PID or converted
into a package map. The selected GL renderer/vendor pair is latched on the
first identity query for a render-control TLS connection. `system_server`,
`surfaceflinger`, and other non-package names remain diagnostic metadata but
cannot select a package profile. The legacy HostConnection path remains
Automatic-only until an equivalent bounded process metadata path is verified.

## Review probe

The test-only probe is kept separate from the product source:

* `NativeRuntime/AndroidEngine/probes/gpu0043-process-scope/externaltests/gpu_identity_scope_test.cpp`
* scoped candidate header:
  `NativeRuntime/AndroidEngine/include/gpu0043/gfxstream/host/guest_gpu_identity.h`
* test-only environment stub:
  `NativeRuntime/AndroidEngine/probes/gpu0043-process-scope/externaltests/stubs/gfxstream/system/System.h`

The scoped include root prevents the GPU0043 review header from overwriting or
being confused with the existing GPU0041 header. The stub supplies only the
offline `gfxstream::base::getEnvironmentVariable` symbol; it is not a product
header and is not an emulator runtime dependency.

The bounded offline command is:

```sh
xcrun clang++ -std=c++17 -Wall -Wextra -Werror -pedantic \
  -I NativeRuntime/AndroidEngine/probes/gpu0043-process-scope/externaltests/stubs \
  -I NativeRuntime/AndroidEngine/include/gpu0043 \
  NativeRuntime/AndroidEngine/probes/gpu0043-process-scope/externaltests/gpu_identity_scope_test.cpp \
  -o /tmp/meomeo-gpu0043-identity-scope-test
/tmp/meomeo-gpu0043-identity-scope-test
```

It passed with `GPU_IDENTITY_SCOPE_PASS`. A temporary pinned QA baseline also
accepted `patch --dry-run -p1`; applying the patch to that temporary fixture
produced both recorded postimage SHA-256 values exactly. No executable probe
binary is checked in.

## Acceptance boundary

This package records source-level and host-only checks only. No gfxstream
translation-unit compile, static archive replacement, native link, VM boot,
ADB run, GUI capture, guest GL readback, Automatic-versus-targeted A/B, runtime
marker, or production promotion was performed for GPU0043. The separate
provenance record is the authoritative source of the hashes, negative runtime
claims, and candidate-only guardrails.
