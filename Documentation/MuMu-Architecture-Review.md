# MuMu reference architecture and MeoMeo priorities

Target observed on 26 October 2026: installed MuMuPlayer Pro 1.9.2
(1009002000), arm64. This source-only summary was added on 29 October 2026.
It contains independently written findings and implementation proposals;
third-party binaries, extracted resources, decompiled code and guest screenshots
remain outside this repository.

## Target binding

| Component | SHA-256 |
| --- | --- |
| MuMu Android Device executable | `a3aba8239816e06d02e34612c06216112ba49a82947c1ca758dad6d60f3e1db9` |
| QEMU dylib | `4d88981af9937cc46d49377ea37f709365484e22bb5272f60d5b8ef32cfc196e` |
| Renderer dylib | `cc3dc1a5776abdb847c324579b7c9c8a39297ec7364e01a9ff5822d91b952792` |
| Input-manager dylib | `3019e61c0bf089717f79d360542f98d4e076c35dc5e71546829adfba18a73ec7` |

## Findings and proof boundaries

| Area | Established finding | Remaining unknown |
| --- | --- | --- |
| CPU/VM | The package includes QEMU ARM64 with Hypervisor.framework imports. A passive three-second sample observed QEMU workers executing through `Hv::Vcpu::run`, `run_once` and `hv_trap`. | This is one version and observed session; no general performance ratio follows. |
| Process layout | QEMU, renderer, input and keymap libraries were loaded into the device process. | This layout does not prove that a shared-process design is required for low latency. |
| Graphics | Native Metal/AGX rendering was present in the passive sample. Renderer metadata and diagnostic/source strings identify ANGLE Vulkan, MoltenVK, swapchains and IOSurface interop. | The active interop branch, complete guest-frame ownership/fence chain and end-to-end zero-copy were not established. |
| Input | Five native functions were analyzed: typed mouse/wheel/multipoint/IME/keyboard dispatch, mapping-worker lifecycle and rotation-aware coordinate conversion. | Indirect/vtable targets are not all resolved. Runtime gesture delivery and latency were not tested. |
| Mapping | One keymap wheel control allocates a touch slot, replaces prior workers and starts a retained worker. | This is not proof that host trackpad scrolling uses the same worker. |
| Resize | Native metadata exposes start/end live-resize hooks, size proposals, scroll and magnify methods. | Handler bodies, interpolation, buffer policy and perceived smoothness were not reconstructed completely. |
| UI | The actual mapping menus expose keyboard/mouse and gamepad, scheme management, import/export and hints. | No scheme was created, saved or exercised during inspection. |

The sampled QEMU main loop and vCPU worker stacks are distinct threads, not a
single fabricated caller chain. IOSurface imports or memory mappings alone do
not establish zero-copy. Embedded configuration examples do not establish the
effective settings of the observed session. Whole-renderer and QEMU Ghidra
analysis timed out after 330 seconds; those failures remain in the local record.

## MeoMeo baseline

The exact [GPU0045 checkpoint](GPU0045-20261026-QA.md) uses Host GPU / ANGLE
Metal with normal `mmap` transport and native IOSurface acceptance false:

```text
guest / gfxstream / ANGLE Metal
  -> gRPC screenshot into MMAP
  -> owned RGBA Data copy
  -> Metal staging-buffer copy
  -> Metal texture / drawable
```

`DisplayBridge.NativeMMapBuffer.copyRGBA` owns the first copy-before-ACK
boundary. `AndroidMetalSurface` copies the owned bytes into its staging-buffer
ring; private texture mode additionally uses a GPU blit. A shared MTLBuffer
upload mode does not remove these CPU copies. The source's IOSurface lease and
Metal-import branches exist, but a historical native receipt does not bind to
the later GPU0045 backend.

## Implementation priorities

These are MeoMeo engineering decisions informed by the findings, not claims
that the corresponding MuMu implementation has been recovered.

1. Rebuild the GPU-backed producer and bridge against the exact current backend.
   Present imported surface textures with bounded ownership and synchronization,
   keeping screenshot readback out of the normal frame path. Promote the native
   capability only after fresh exact-package acceptance.
2. Retain process isolation when useful. Shared GPU resources can cross the
   engine/player boundary; removing copies does not require embedding QEMU into
   the SwiftUI application.
3. Separate guest production rate, host presentation rate and idle policy. Use
   a bounded queue, discard stale frames and measure input-to-present latency.
   Callback counts must remain separate from game FPS and panel refresh.
4. Keep guest resolution/DPI stable during ordinary window resizing. Adjust the
   viewport, drawable and input transform while dragging. A real guest-size or
   rotation change uses a generation transaction and replaces buffers only when
   their dimensions change.
5. Keep keyboard, text, pointer, trackpad, gamepad and macros behind one typed
   dispatcher with touch-slot ownership and focus-loss cancellation. Store map
   locations in normalized guest-surface coordinates. The editor remains native
   SwiftUI under the repository host UI contract.

Acceptance must include pixel correctness, fence/lease lifetime, rotation,
resize, reconnect, occlusion, clean shutdown, root/Store continuity and a visible
Host GPU soak. A matched-workload benchmark is still required before claiming
reduced RAM, native-equivalent latency or 240 FPS.

## Evidence references

The local `MuMu-REA-20261026` record retains fifteen indexed REA records,
target hashes, subsystem reports and separate ordinary macOS `sample`/`vmmap`
observations. Selected REA IDs:

- QEMU Mach-O: `ev_206c9490977dc3ca97f71ee445c8ad55c796a3b600062ad6761325639281d04b`.
- Renderer Mach-O: `ev_904bf16bfb0d85fe17a56cec979cc9905fa0a232f2761abe7c7bcc757bb91386`.
- Input dispatcher: `ev_822566c1571fef6877705bb4ccbeedba3b0f1edf953e6bfc854fd83e0d09df86`.
- Rotation conversion: `ev_4a8295f813735707add20bda8276b29038711cf16b012e5fd3b656eefd09202c`.
- Host resize metadata: `ev_0821c5b445d485154519f30c5e29bf0830104e467cbba04286370362c47e4536`.

These records are version-bound analysis evidence. They do not certify Play
Integrity, Google services, game compatibility or third-party redistribution.
See also [QEMU accelerators](https://www.qemu.org/docs/master/system/introduction.html)
and [Apple Metal textures](https://developer.apple.com/documentation/metal/mtltexture)
for platform API context; those references do not prove MuMu's active branches.
