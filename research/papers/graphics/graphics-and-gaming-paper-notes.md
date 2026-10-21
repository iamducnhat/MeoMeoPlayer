# Graphics and gaming emulator paper notes

Research date: 2026-10-15 (Asia/Ho_Chi_Minh)

Target hardware and workload: MacBook Pro with M3 Pro and 18 GB unified memory; one rooted Android guest; root memory inspection must remain available during the same Liên Quân Mobile session. This memo records paper evidence and primary-source implementation constraints. It does not report a benchmark of this project.

## Reading record

### 1. Trinity, OSDI 2022

**D. Gao, H. Lin, Z. Li, C. Huang, Y. Liu, F. Qian, L. Gong, and T. Xu, “Trinity: High-Performance Mobile Emulation through Graphics Projection,” Proceedings of the 16th USENIX Symposium on Operating Systems Design and Implementation (OSDI ’22), pp. 285–301, 2022.**

- [USENIX paper page](https://www.usenix.org/conference/osdi22/presentation/gao)
- [Open PDF](https://www.usenix.org/system/files/osdi22-gao.pdf)
- [Artifact repository](https://github.com/TrinityEmulator/TrinityEmulator)
- [Evaluation scripts and data](https://github.com/TrinityEmulator/EvaluationScript)
- Sections read: §§1–2 (motivation, OpenGL ES API classes and workload measurement), §§3–6 (projection space, shadow contexts/resource handles, elastic flow control and data teleporting), §7 (implementation), §§8.1–8.3 (evaluation and ablations), §9 (related work and limitations).

The paper classifies graphics calls into context-setting, resource/handle, and drawing operations. The key observation is that context and resource handles are small guest-side values, while the actual buffers, shaders, textures, and synchronization objects live in host GPU state. Trinity projects selected shadow contexts and resource handles into a small guest-memory region, allowing most calls to proceed without a synchronous guest-to-host round trip. The host later aligns its contexts and resources asynchronously. The paper reports 99.93% of calls without synchronous host execution in the evaluated workload; 26% of those are resolved entirely in the projection space, while the remaining 74% still need host-side allocation/population/drawing work.

The workload measurements are useful for sizing the transport, but are not an Apple benchmark: the top-100 3D apps produced a mean of 2,188 graphics API calls per frame (median 1,587, maximum 27,609), and mean graphics data of 22.15 MB/s (median 0.99 MB/s, maximum 1,090.49 MB/s). The paper also maps the same control/resource/draw distinction to Vulkan concepts such as `VkInstance`, `vkCreateBuffer`, and `vkCmdDraw`; this supports keeping GLES and Vulkan as separate guest API paths over a common transport rather than treating Vulkan as a GLES afterthought.

The implementation replaces the guest `libGLES` with a library exposing standard OpenGL ES 2.0–3.2 and EGL while maintaining the projection space and flow control. A QEMU virtual PCI device and guest driver carry packets to a host render engine. The host uses desktop OpenGL. The implementation is approximately 118K lines of C/C++, of which about 2K are OS-specific; it hosts Android-x86 9.0 on QEMU 5.0. The OSDI evaluation used Windows 10/11 and macOS 10/11/12 on Intel/AMD x86 hosts, not Apple Silicon, and used Intel Houdini for ARM app compatibility. The reported 80–110% (93.3% average) native performance and 97.2% launch/support result therefore cannot be transferred to an M3 Pro.

The paper’s most relevant engineering lesson for Liên Quân is that average FPS alone is insufficient. Removing flow control produced 20× more control-flow oscillations; animations became visibly unsmooth even when total FPS changed little. Removing the projection space reduced average FPS by 6.1× with the 60-FPS restriction and 8.6× without it. Removing adaptive data teleporting caused 1.7×/2.2× FPS degradation, and the adaptive transport averaged 5.3× the throughput of `goldfish-pipe` in the paper’s synthetic 4 KB–128 MB transfer test. These numbers are scoped to Trinity’s x86/QEMU/Windows experiment; the design implication is portable: measure frame-time variance, queue stalls, and input-to-present latency, not only FPS.

### 2. Trinity, TOCS 2024 extension

**H. Lin, Z. Li, D. Gao, Y. Liu, F. Qian, T. Xu, B. Xiao, and X. Qin, “Trinity: High-Performance and Reliable Mobile Emulation through Graphics Projection,” ACM Transactions on Computer Systems, vol. 42, no. 3–4, Article 6, 2024, DOI 10.1145/3643029.**

- [ACM DOI](https://doi.org/10.1145/3643029)
- [Author-hosted open PDF](https://thucloud.com/zhenhua/papers/TOCS%2724%20Trinity%20Emulator.pdf)
- Sections read: §§2.1–2.2 (graphics semantics and Pixel 5a workload instrumentation), §§3–6 (architecture, projection, flow control and data teleporting), §§7–8 (runtime quarantine/state introspection and implementation), §§9.1–9.3 (methodology, compatibility/reliability and ablation), §10 (related work).

This is the expanded version of the OSDI paper and is treated as the same Trinity line of work, not independent performance evidence. It adds a runtime quarantine and state-introspection pipeline for cross-layer failures caused by asynchronous guest/host execution. This is directly relevant to a production emulator: lifecycle bugs around buffers, shaders, surfaces, and multi-threaded Unity/Unreal rendering can produce a guest crash or host corruption far away from the original call. The proposed debugging model captures guest/host API and state flows, quarantines the failure scene, and mutates relevant state/API parameters to isolate the root cause.

The expanded paper instruments vanilla Android 11 on a Google Pixel 5a (Snapdragon 765G, 6 GB RAM, 128 GB storage, 1080p display) and plays a full game set for each of the top-100 3D Google Play games. Emulator comparisons use 4 vCPUs, 4 GB RAM, 64 GB storage, 1920×1080 and 60 Hz; 3DMark/GFXBench runs are repeated five times, and the random 10K-app test uses model-based UI actions for 10 minutes per app. These details are useful as a test protocol template, but the host platforms are still Windows/Linux x86 or Android hardware, not the target M3 Pro.

The revised paper reports about 97% average native performance and 99.3% reliable app support in its own environment; Trinity 2.0 launched 99.73% of the 10K apps. The reliability improvements add 12.8% on the high-end and 26.2% on the middle-end test machine relative to the original Trinity in the standard graphics benchmarks. The paper reports an average 466 KB projection-space footprint (maximum 1,021 KB) per app, 2.7%/5% average FPS gain from flow control, and 1.7×/2.2× degradation without data teleporting. Again, these are scoped results rather than an M3 Pro prediction.

The paper is especially useful for frame pacing. It explains that a long host-side processing delay increases the guest frame delta, so the app may skip essential animation frames even when the reported FPS remains high. For Liên Quân, this means the runtime must expose a frame-time and missed-present diagnostic, with separate counters for guest simulation, guest-to-host queue wait, host GPU execution, display-link wait, and input injection. A 60-FPS display mode is a safe initial target; a 120-FPS mode should only be enabled when the selected guest display profile and the game actually expose and use it.

### 3. Android graphics virtualization in KVM/ARM, IEICE 2017

**S. Park, B. Park, U. Lee, and C. Park, “Virtualizing Graphics Architecture of Android Mobile Platforms in KVM/ARM Environment,” IEICE Transactions on Information and Systems, vol. E100-D, no. 7, pp. 1403–1415, 2017, DOI 10.1587/transinf.2016EDP7435.**

- [Publisher page](https://globals.ieice.org/en_transactions/information/10.1587/transinf.2016EDP7435/_p)
- [Open PDF](https://www.jstage.jst.go.jp/article/transinf/E100.D/7/E100.D_2016EDP7435/_pdf)
- Sections read: §§1–3 (motivation and Android Jelly Bean graphics stack), §4 (split frontend/backend device drivers, file-descriptor mapping, VSync and sharing), §5 (Fence reuse/close coalescing and virtual-interrupt optimization), §§6.1–6.3 (prototype, benchmarks and overhead), §§7–8 (limitations and conclusions).

This paper is old and uses Android Jelly Bean, ION, a Mali-T604 and KVM/ARM, so its API/device details cannot be copied directly into a modern Android guest. Its enduring result is the dependency graph that must be preserved across any Android graphics virtualization boundary: buffer allocation, GPU submission, Fence synchronization, SurfaceFlinger/HWComposer and VSync. The proposed split device model maps guest and host addresses and file descriptors, sends asynchronous requests to host worker threads, and returns completion with virtual interrupts.

The prototype ran on an Exynos 5250 Arndale board (dual-core Cortex-A15 at 1.7 GHz, 2 GB RAM, Mali-T604), with Android JB-MR1/Linux 3.9 guest, one vCPU and 512 MB guest RAM. The workloads were Nenamark2, RD3D, Bonsai, XBenchmark and KFS/GLBenchmark. With unsaturated vCPU, normalized results were 99.6%, 97.9%, and 96.1% of native for the first three tests; CPU-saturated tests fell near 80–90%. Fence and virtual-interrupt optimizations added up to 2–3 FPS, optimized about 60% of frontend-driver and 50% of backend-driver time, and the guest VSync was relayed at the host’s 60 Hz. These results are not evidence for M3 Pro speed; they show why VSync and CPU contention must be measured alongside GPU throughput.

For our design, retain a modern equivalent of explicit per-resource completion tokens and a guest display clock. Metal `MTLFence`/`MTLEvent`/`MTLSharedEvent` can implement the host-side resource ordering, but Android guest Fence and Choreographer semantics must remain visible to the guest. Do not replace guest synchronization with an unbounded host queue: that produces input-to-present jitter and stale resource lifetime bugs.

### 4. DAOW, MobiCom 2019

**Q. Yang, Z. Li, Y. Liu, H. Long, Y. Huang, J. He, T. Xu, and E. Zhai, “Mobile Gaming on Personal Computers with Direct Android Emulation,” Proceedings of the 25th Annual International Conference on Mobile Computing and Networking (MobiCom ’19), pp. 1–15, 2019, DOI 10.1145/3300061.3300122.**

- [Author-hosted PDF](https://tianyin.github.io/pub/daow.pdf)
- [ACM DOI](https://doi.org/10.1145/3300061.3300122)
- Sections read: §§1–3 (AOVB baseline, smoothness metric, bottleneck and optimizations), §§4.1–4.7 (game profiling, binary/syscall strategy, security, context-aware mapping and progressive anti-aliasing), §§5.1–5.3 (user-study data and microbenchmarks), §6.

DAOW is a direct-execution Windows/x86 system rather than a conventional isolated VM, so it is a design comparison rather than a candidate backend for the rooted Android guest. Its value for this project is gaming-specific measurement and input design. The paper’s user-calibrated smoothness metric penalizes frame-rate drops between consecutive seconds, and it reports that a heavy game can have the same average FPS but different perceived smoothness when frame-time variation differs. The baseline AOVB emulator’s smoothness was at most 0.12 on average for heavy 3D games; VMM context switches cost 3.4 µs versus 0.4 µs for native Android-x86 in the cited microbenchmark, and heavy games generated 20+ active threads and over 10K context switches per second.

DAOW uses shared memory for bulk graphics transfer and measured an 85% reduction in rendering-pipeline latency relative to its AOVB-with-VT baseline on the paper’s 4-core Intel i5-3470 test PC. Its context-aware mapping detects on-screen button textures/positions from OpenGL drawing and maps changing controls to nearby keyboard keys, while its progressive anti-aliasing tries framebuffer alignment, MSAA, then FXAA, falling back to no extra AA when smoothness suffers. The mapping idea is relevant to a MOBA, but a rooted isolated guest should inject Android touch events through an explicit input bridge and keep mapping deterministic; automatic texture inspection can be an optional assist, not the source of truth.

DAOW explicitly retained emulator-identifying fingerprints instead of hiding the emulator, and its paper does not establish Play Integrity. This is a useful warning: excellent game smoothness and a game-oriented mapping layer do not imply acceptance by a game’s anti-abuse or integrity backend.

## Current primary implementation sources

### gfxstream

[AOSP gfxstream README, current main](https://android.googlesource.com/platform/hardware/google/gfxstream/+/refs/heads/main/README.md)

The current README describes gfxstream as a code generator and library set for serializing/forwarding graphics calls from a VM guest to a host, between processes, or over sockets. Its Vulkan design lists a 1:1 guest-encoder-thread to host-decoder-thread model, virtio-gpu/goldfish/test transports, an io_uring-style ring buffer, and Perfetto tracing. It emits `libgfxstream_backend` artifacts including a `dylib` target, but its current project-ideas list still calls out “new OS support (… MacOS)”, hypervisor integration, and display virtualization. Therefore we can reuse its protocol/code-generation concepts and investigate a macOS host port; we must not call current upstream gfxstream a turnkey production Metal backend.

The first prototype can use the official Android Emulator’s ARM64 guest and `-gpu host` path. The current Android documentation says Apple Silicon supports VM acceleration and that `-gpu host` can enable MoltenVK on macOS for accelerated Vulkan; it also lists software fallback modes. This is a fast way to validate boot, root, input and target-app behavior while a controlled rooted AOSP image and a Metal-capable renderer are developed.

### ANGLE

[ANGLE repository README, current main](https://chromium.googlesource.com/angle/angle/)

The current README describes translation of OpenGL ES 2.0/3.0/3.1 to Vulkan, desktop OpenGL, OpenGL ES and Direct3D, with a current capability table that lists Metal as a complete macOS backend for the marked GLES levels. The same table does not mark GLES 3.1/3.2 as complete on Metal, so the exact extension/API set must be queried and tested at runtime. ANGLE’s shader translator and validation layer are useful for stable GLES semantics, but GLES conformance does not establish Android game compatibility or Play Integrity.

### Metal and Apple VM primitives

- [Metal resource synchronization](https://developer.apple.com/documentation/metal/resource-synchronization)
- [Metal synchronization events](https://developer.apple.com/documentation/metal/about-synchronization-events)
- [MTLStorageMode.shared](https://developer.apple.com/documentation/metal/mtlstoragemode/shared)
- [Smooth frame rates with a Metal display link](https://developer.apple.com/documentation/metal/achieving-smooth-frame-rates-with-a-metal-display-link)
- [Metal feature-set tables](https://developer.apple.com/metal/feature-sets/)
- [Metal feature availability table](https://developer.apple.com/metal/availability/)
- [MTLGPUFamily.apple9](https://developer.apple.com/documentation/metal/mtlgpufamily/apple9)
- [MacBook Pro M3 Pro technical specifications](https://support.apple.com/en-us/117736)
- [Apple Virtualization framework](https://developer.apple.com/documentation/virtualization)

On Apple silicon, Metal’s shared storage is system memory accessible by CPU and GPU; the application must synchronize CPU/GPU access. Use shared storage for the small command/control/input rings where this is beneficial, and private/heaped resources for GPU-only textures and render targets. The Metal synchronization documentation distinguishes fences (same-device pass dependencies), events (cross-queue dependencies) and shared events (CPU/GPU/process boundaries). The Metal display-link sample is directly relevant to pacing and input latency.

The ASTC reading needs a platform-family distinction. Apple’s current table maps the M3 series to **Apple GPU family 9**, and Apple’s MacBook Pro specifications identify the target M3 Pro configuration as an M3 Pro chip with an 18-core GPU; the Apple-family table lists ASTC pixel formats from Apple2 onward, with the Apple9 column providing `Filter` and `Sparse` capability. The separate `Mac2` entry says “Not available” for ASTC, but Apple also states that an Apple-silicon `MTLDevice` reports Mac2 because it supports the union of the Apple and Mac families. Therefore, the Mac2 ASTC cell or a Mac-only feature gate must not be used to conclude that an M3 Pro cannot bind ASTC. Query the Apple family (`supportsFamily(.apple9)` where available), check the exact `MTLPixelFormatASTC_*` usages needed by the renderer, and validate texture creation/usage on the selected OS/backend. Keep a tested ASTC LDR decode/transcode cache as a conditional fallback for a backend or format/usage combination that cannot create the required texture; it is not an unconditional Mac path. The guest must still advertise `GL_KHR_texture_compression_astc_ldr`/Vulkan ASTC only when the entire selected path has passed these format and shader tests. This is a correctness gate for game assets, not a claim that native ASTC has been benchmarked in this project.

## Architecture decisions for this project

### Choose native ARM64 guest execution first

Apple Silicon and an ARM64 Android guest have the same instruction-set family, so the Liên Quân workload should not require the x86-host/Houdini route used by both Trinity and DAOW. The base image should be a controllable ARM64 AOSP/development image with root `adbd`, a dedicated privileged memory-reader service, and a coherent Android graphics stack. Keep an optional ARM32 translation path only if the target APK demonstrably requires it; do not make it part of the first gaming path.

### Use a two-plane graphics transport inspired by Trinity

The guest graphics library/driver path should carry a low-latency control plane (handles, contexts, state changes, fences, frame submissions) and a data plane (buffer/texture uploads) over shared memory/ring buffers. Avoid a synchronous host interaction for every GLES/Vulkan call. Track guest resource lifetime explicitly, and keep the guest-visible Fence and display/VSync timeline authoritative. On the host, use bounded queues and adaptive batch sizes; never allow data batching to grow until it changes input or frame age.

The initial backend split should be:

1. GLES: guest GLES/EGL semantics through gfxstream or ANGLE-compatible translation, with Metal as the macOS renderer where the advertised GLES/extension set is complete.
2. Vulkan: gfxstream’s active Vulkan path as the primary investigation target, with MoltenVK or another tested Vulkan-to-Metal layer on macOS. Keep Vulkan resource/synchronization semantics separate from GLES emulation.
3. Software fallback: SwiftShader or another software path for boot/diagnosis and an explicit per-game fallback, never silently mixing software rendering into a latency-sensitive session.

The current upstream gfxstream README lists MacOS support as a project idea, so the macOS host layer needs a real build and conformance gate before it is selected as the product default. The official Android Emulator `-gpu host`/MoltenVK path is the useful early integration reference, not evidence that a custom rooted image is production-ready.

### Treat frame pacing as a first-class subsystem

For Liên Quân, the initial profile should expose 60 Hz and report the actual guest display mode to Android. Add 90/120 Hz as selectable modes only after the guest display, SurfaceFlinger/Choreographer timing and the app’s own device logic all use those modes. Do not claim that setting a host window to 120 Hz unlocks a game’s 120-FPS mode.

The host should drive presentation from a Metal display link, use a bounded two- or three-buffer policy, and expose these counters in an optional diagnostic overlay:

- guest simulation/render thread time;
- guest-to-host queue wait;
- host command-buffer GPU time;
- Fence/event wait time;
- display-link wait and present-to-display age;
- dropped/late frames and frame-time p50/p95/p99;
- input event timestamp to guest receipt and guest receipt to present.

The frame-pacing controller must preserve the guest’s VSync cadence rather than “smooth” by inventing frames. If the host is late, it should report the miss and recover queue depth rather than allowing stale frames to accumulate.

### Preserve Android texture and buffer semantics

The first Liên Quân graphics gate must include GLES 3.x/Vulkan format queries, ASTC LDR textures in linear and sRGB variants, mipmaps, sampler state, framebuffer readback, alpha/blend behavior, depth/stencil and shader precision. On M3 Pro, treat Apple9 ASTC support as a capability to probe, not as an automatic extension promise: confirm the exact `MTLPixelFormatASTC_*` texture creation and sampling path before exposing the guest extension. Use the decode/transcode path only when that probe or the selected backend cannot implement the requested format/usage. Retain buffer aliasing and synchronization semantics across guest Fence and host Metal events.

### Build MOBA controls around real touch semantics

Liên Quân should have a dedicated mapping schema, but it remains one rooted gameplay profile. The input bridge should support:

- at least ten simultaneous absolute touch contacts with stable pointer IDs;
- a left virtual-joystick region that converts keyboard/WASD or a left stick into a continuous touch contact, with adjustable dead zone and release behavior;
- right-side skill/attack taps and press/hold actions with explicit coordinates stored in normalized guest-display space;
- a camera/aim drag mode driven by relative pointer deltas, with pointer capture/confine, sensitivity, acceleration off by default, and an explicit toggle back to normal host cursor mode;
- touch coordinate transforms that account for rotation, display scale, crop, status/navigation bars, notch/inset, and any host window resize;
- high-rate host event capture with deterministic guest delivery. Coalesce only redundant motion events; never coalesce down/up or pointer-ID changes;
- gamepad axes/buttons mapped to Android input codes, configurable dead zones and trigger ranges, and optional rumble/haptic routing;
- virtual accelerometer/gyroscope with configurable orientation and sample rate. A 100 Hz default is a reasonable starting setting; the profile must permit 60/100/200 Hz and record timestamps for diagnosis;
- audio input/output routing with a bounded buffer and visible latency counters.

Automatic button discovery based on rendered textures can be offered as a mapping assistant, following DAOW’s idea, but the saved Liên Quân map must be explicit and deterministic. The memory reader must remain active in this same profile/session; it can stream process reads in bounded chunks and expose a scan budget so a large dump does not silently create frame-time spikes.

### Budget the M3 Pro’s 18 GB unified memory

The 18 GB number is shared by macOS, the Android guest, host renderer, file cache and tools. The first single-instance configuration should start with a 6 GB guest RAM cap, a 1080p guest display, one graphics context, and an explicit host memory budget; the exact cap must be adjusted after observing actual Liên Quân working set and swap pressure. A 4 GB guest may be useful for a low-memory compatibility profile, but it should not be assumed to carry modern game assets without measurement. Do not promise multiple instances on 18 GB until a stress test proves no swap and acceptable frame-time variance.

Keep the memory reader out of the frame path: read process mappings in bounded chunks via the privileged guest service, stream results to macOS, and avoid making a second full copy of the app’s heap. Rate-limit continuous watches, label their CPU/transport cost, and let the user choose a scan budget while preserving root and process access. This satisfies the requirement that root and memory inspection exist during gameplay without making a large scan an invisible frame-pacing variable.

## Play Integrity boundary

[Official verdict documentation](https://developer.android.com/google/play/integrity/verdicts) says `MEETS_DEVICE_INTEGRITY` means a genuine, certified Android device; on Android 13 and higher it includes hardware-backed proof of a locked bootloader and a certified manufacturer image. The same documentation says a blank device verdict can result from signs of compromise such as being rooted or from an emulator that does not pass Google Play integrity checks. `MEETS_VIRTUAL_INTEGRITY` is a conditional label for apps released to Google Play Games for PC and describes an approved emulator powered by Google Play services that passes system integrity/core compatibility checks.

Consequently, a locally built rooted emulator with a memory reader and a selectable model profile cannot be promised to produce `MEETS_DEVICE_INTEGRITY`, and selecting a Pixel/Samsung model string does not create Google certification or hardware attestation. Root plus same-session memory access and an accepted hardware-backed Play Integrity verdict are potentially conflicting requirements. The engineering target can be: coherent device behavior, licensed Google components only through an eligible path, correct GMS integration, a real server-verified verdict test, and documented per-game behavior. It cannot be an unconditional promise that an independent rooted Mac emulator will be accepted by Liên Quân’s backend.

Do not hide this conflict behind two “root” and “game” profiles when the required workflow is one session. The product should expose the actual state: root/memory inspection enabled, device profile, boot/SELinux state, GMS/certification status, and the last verified Integrity response. If the user needs a truly certified/strong-integrity session, that is a separate externally authorized environment or certification path, not a local model-setting switch.

## Small but high-value settings group

The first settings surface should be deliberately bounded but complete for the target game:

| Group | Settings to expose | Default/guardrail |
|---|---|---|
| Guest identity | model label, manufacturer, device/fingerprint fields, Android API, ABI, locale/timezone, density, display resolution/orientation | coherent ARM64 profile; warn that identity is not certification |
| Graphics API | GLES/Vulkan selection, host backend, extension/format report, ASTC fallback mode, shader cache, readback mode | host accelerated path; explicit software fallback; fail loudly on unsupported ASTC |
| Display/pacing | 60/90/120 Hz guest mode, resolution, DPI, VSync policy, queue depth, background FPS | 60 Hz; bounded queue; no frame interpolation |
| Resources | guest RAM, vCPU count, host graphics budget, storage, texture cache, memory-reader scan budget | single instance; 6 GB starting guest cap; tune after measurement |
| Root/debug | root adbd, privileged memory service, SELinux/debug state, ADB port, logs/traces | enabled in the same session; status visible |
| Liên Quân input | joystick region, skill/tap regions, pointer capture, relative camera drag, multi-touch, key/gamepad map | deterministic normalized coordinates; >=10 pointer slots |
| Sensors/media | gyro/accelerometer orientation and rate, GPS route, camera, microphone, speaker/headphones, haptics | virtual sensors timestamped; host devices opt-in |
| Network | NAT/bridged mode, DNS, latency/jitter/loss simulator, proxy/CA for development | NAT default; simulation off unless requested |
| Lifecycle | cold boot, quick boot/snapshot, clone/export, per-instance data directory | snapshots only after GPU/resource-state tests |
| Diagnostics | frame-time histogram, input-to-present, GPU/CPU/RAM, queue/fence waits, guest logs, trace export | off by default except lightweight counters |

## What the papers establish and what they do not

Established by the readings: graphics API remoting can be made much less stall-prone by projecting lightweight contexts/handles, using shared/ring transport, and adapting data persistence/notification; Android graphics virtualization must preserve buffer allocation, fences and display timing; game experience is strongly affected by frame-time variation, rendering latency and input mapping; reliability must be debugged across guest and host lifetimes.

Not established: any Trinity/DAOW/Park number on an M3 Pro; a complete current gfxstream-on-Metal product; Liên Quân compatibility; root plus process-memory tooling in the same runtime; Play Protect certification; a server-verified Play Integrity verdict; hardware attestation; or acceptance by the game publisher. Those are implementation and external verification gates for the next work.
