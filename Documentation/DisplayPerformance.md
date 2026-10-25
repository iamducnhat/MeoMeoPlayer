# Display performance engineering

This record separates Android rendering, capture, Metal command completion,
drawable presentation and physical display refresh. A counter at one stage
does not establish the rate or latency of another stage.

## Current measurements

The 19 October 2026 baseline and subsequent experiment receipts are stored in
`~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/bottleneck-removal`.
The earlier installed candidate and long-soak evidence remain in the sibling
`target-240fps-143147` directory. Results are specific to each executable,
engine, workload and visibility state. Do not merge those populations.

The previous long soak contained 88 seconds with a flat positive-presentation
counter while receive and command-completion counters advanced. That evidence
alone cannot establish a frozen visible window. New visibility and drawable
diagnostics must be used before attributing a cause.

## Source-backed decisions

| Purpose | Source and implication | Engineering boundary |
| --- | --- | --- |
| Distinguish a displayed drawable from a skipped frame | Apple's [`MTLDrawable.presentedTime`](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime) is zero when the drawable has not been presented or its frame was dropped. | Record positive presentation separately from callback count and zero-time callbacks. Never invent presentation timestamps from command completion. |
| Suspend unnecessary work for a fully covered window | [`NSWindow.occlusionState`](https://developer.apple.com/documentation/appkit/nswindow/occlusionstate-swift.property) reports whether at least part of the window is visible. | Use actual window visibility/miniaturization/occlusion, not application activation. A background window may still be visible. Keep the latest frame and resume without clearing the last texture. |
| Avoid drawable-pool stalls | Apple's [`CAMetalLayer.nextDrawable()`](https://developer.apple.com/documentation/quartzcore/cametallayer/nextdrawable()) and [onscreen rendering guide](https://developer.apple.com/library/archive/documentation/Miscellaneous/Conceptual/MetalProgrammingGuide/Render-Ctx/Render-Ctx.html) describe the limited pool and recommend acquiring the drawable late. | Select a usable texture before requesting a drawable. Skip fully occluded presentation. Track unavailable drawables separately from failures. |
| Reuse memory without a CPU/GPU race | Apple documents [CPU/GPU synchronization](https://developer.apple.com/documentation/metal/synchronizing-cpu-and-gpu-work) and [triple buffering](https://developer.apple.com/library/archive/documentation/3DDrawing/Conceptual/MTLBestPracticesGuide/TripleBuffering.html). | A producer cannot overwrite storage still read by the GPU. Shared memory does not remove lifetime and completion requirements. |
| Avoid immediate GPU readback synchronization | Khronos's [Pixel Buffer Object guide](https://wikis.khronos.org/opengl/Pixel_Buffer_Object) explains why mapping a PBO immediately after `glReadPixels` forfeits the asynchronous advantage. | Use separate bounded producer/readback slots and the existing gfxstream worker ownership. Capability, priming, resize, recording ownership and stale frames must be tested. |

These APIs predate macOS 27 and are available under this repository's minimum
target. This performance work does not introduce ordinary AppKit host controls
or change the native SwiftUI control contract.

## Incremental changes and required evidence

1. Reuse owned CPU frame allocations. Copy MMAP bytes before ACK, then retain
   an owned lease until all `Data`/image consumers release it. Never wrap the
   producer's writable MMAP as a no-copy frame. Pool exhaustion must fall back
   to owned allocation without overwriting a live lease or waiting on UI/GPU.
2. Coalesce work while the guest surface cannot be presented. Preserve one
   latest pending frame and the completed texture, resume on visibility
   changes, and fence stale callbacks across clear/resize generations.
3. Keep capture pacing bounded. An absolute schedule may avoid accumulating
   wakeup lateness, but missed periods must be skipped without a catch-up
   queue or concurrent screenshot writes into a consumer-owned slot.
4. Evaluate an opt-in native RGBA asynchronous readback sink inside the engine.
   The existing unary/MMAP ownership protocol remains the initial consumer
   boundary. Requests requiring transformations retain the existing correct
   path. An occupied recording callback must not be stolen. Lower RPC return
   time is insufficient evidence unless frame sequence and freshness advance.

Items in this list describe implementation and acceptance requirements; they
are not a claim that the installed engine already supports every route.
Check the dated experiment report and installation receipt for runtime status.

## Acceptance

Use the same resolution and the project's own shader workload before/after.
Keep warmups separate, retain all slow runs, record actual renderer and binary
identities, and run no compiler or profiler during a measured population.
Measure receive/capture throughput, draw submissions and positive drawable
presentation independently. Record window occlusion and skipped/unavailable
drawables alongside positive-present timestamps.

Exercise hide/minimize/restore, stop/reconnect and resize without retiring a
buffer before GPU completion. Retain an older raw frame/image across pool
exhaustion and resize and verify its bytes are unchanged after subsequent
producer writes. Verify recording still acquires full-rate image demand.

The final gate requires actual hardware Metal, no new transport or GPU errors,
bounded memory/work queues, and a longer visible workload after short tests.
Static UI policy or a command-buffer completion is not proof of scanout,
game performance, accessibility acceptance or Apple approval. A 120 Hz panel
cannot establish 240 distinct physical refreshes per second.

## Native IOSurface transport candidate (20 October 2026)

CPU virtualization and display transport are separate paths. A sample of the
private validation engine on 20 October contains `qemu_hvf_cpu_thread_fn`,
`hvf_vcpu_exec` and Apple's `Hv::Vcpu::run()`. That session therefore uses
Hypervisor Framework for the guest CPU. The QEMU executable name alone does
not establish whether a session uses hardware virtualization or TCG. It also
does not establish GPU acceleration or end-to-end frame latency. QEMU's
[accelerator documentation](https://www.qemu.org/docs/master/system/introduction.html#virtualisation-accelerators)
describes the distinction.

The inspected MacSubsystemForAndroid implementation uses the same CPU
acceleration model: its [`VirtualMachine.arguments`](https://github.com/harkhowalia-1/MacSubsystemForAndroid/blob/main/apple/Subsystem/Model/VirtualMachine.swift)
launches `qemu-system-aarch64` with `-machine virt -accel hvf -cpu host`.
Its [architecture document](https://github.com/harkhowalia-1/MacSubsystemForAndroid/blob/main/docs/ARCHITECTURE.md)
describes per-app Android virtual displays streamed through scrcpy/H.264 into
separate Mac app processes. It also lists accelerated guest GPU rendering as
a next step. Its FAQ's near-native CPU claim is therefore not evidence of
near-native game rendering, zero-copy display transport, or measured parity
with MeoMeoPlayer. These observations are source inspections dated
20 October 2026, not a benchmark of that project.

The opt-in candidate removes CPU pixel readback from the normal display
transport. It still performs one GPU blit from gfxstream's ColorBuffer into
an IOSurface-backed ANGLE pbuffer. "CPU-zero-copy display transport" describes
this boundary; it does not mean that Android renders directly into the final
drawable or that every GPU copy in the system has disappeared.

The producer uses three leased IOSurfaces, a total producer allocation limit
of 128 MiB, and a fence before publishing a frame. The consumer receives an
IOSurface Mach send right, authenticates the exact engine PID, and creates an
`MTLTexture` over the shared surface. A lease remains alive while a GPU command
or the currently displayed texture can still sample it. Its ACK contains the
client nonce, request ID, slot, generation and sequence, and is checked against
the kernel-authenticated client identity. Elapsed time alone never authorizes reuse.
Fence failures quarantine storage until completion is known.

This design uses Apple's documented
[`makeTexture(descriptor:iosurface:plane:)`](https://developer.apple.com/documentation/metal/mtldevice/maketexture(descriptor:iosurface:plane:)),
[`IOSurfaceCreateMachPort`](https://developer.apple.com/documentation/iosurface/iosurfacecreatemachport(_:)),
and [`addCompletedHandler`](https://developer.apple.com/documentation/metal/mtlcommandbuffer/addcompletedhandler(_:)).
ANGLE documents the pbuffer binding in
[`EGL_ANGLE_iosurface_client_buffer`](https://chromium.googlesource.com/angle/angle/+/main/extensions/EGL_ANGLE_iosurface_client_buffer.txt).
The initial implementation uses a completed producer EGL fence before IPC,
rather than claiming cross-process Metal shared-event synchronization.

`MEOMEOPLAYER_IOSURFACE=1` opts a launch into this candidate and persists the
unique service name in its `RuntimeSession`. The Python bridge then handles
input and a non-pixel status keepalive. It requests no screenshots while the
native display is active unless an explicit image consumer, such as recording,
requests the compatibility capture path. Compatibility capture is a separate
CPU readback and must be excluded from native transport timing.

The candidate's dated build, pixel/lifetime, lifecycle and matched measurement
evidence belongs in
`~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport`.
Source implementation and successful linking alone do not establish runtime
acceptance, reduced physical footprint, or a performance improvement.

During validation, a successful IOSurface transfer and a successful Metal
presentation callback still produced a black image. An independent diagnostic
readback found that the producer's 1600 × 900 BGRA surface contained 5,760,000
zero bytes. This is a failed pixel gate, not display acceptance. The diagnostic
readback is excluded from performance measurements; the normal display path
does not use it. Correct pixels, bounded lease reuse and lifecycle recovery
must pass before comparing frame throughput or memory against the CPU path.

The subsequent native-default-framebuffer bridge fix passed the phase05 pixel
gate: 19 distinct frame barcodes across three bursts, correct BGRA channels and
top-down orientation, plus an unchanged held surface while three competing
frames advanced. The actual Metal window displayed the barcode workload and
Home. Screenshot capture and a decoded 34.77-second recording also passed;
the explicit recording compatibility capture stopped when recording ended.
A controlled private-player crash retained the same engine process and guest
boot, and the replacement player displayed the retained surface after its
window became visible. These are functional observations, not a measured FPS
or RAM improvement. Full package provenance, rotation behavior and matched
performance acceptance remain separate gates.

The phase06 engine later shut down through its idle watchdog (`Idled to long,
shutting down`), while its player process remained alive and displayed the
failure state. This was a graceful engine shutdown, not an observed exit-11
crash. The non-pixel status keepalive must be verified against the watchdog's
actual activity rules before a sustained native run can be accepted. Pixel
correctness by itself does not establish idle-session stability.

The phase06 power-management log subsequently showed a 1,073-second sleep
ending in DarkWake at 16:52:48 local time, the exact second recorded by the
engine's idle shutdown. The engine's `IdleInterceptor` uses Unix wall time
for its 900-second deadline, so the sleep interval can expire the deadline
before the periodic status request runs after wake. A later awake session
recorded more than 69 successful status requests without a capture cycle or
an idle shutdown. The earlier one-second capture-metrics file was a stale,
dirty-gated snapshot; it did not establish an early bridge exit or input EOF.

The IOSurface bridge now also owns a long-lived, state-only
`streamNotification(Empty)` subscription. The bundled controller keeps this
RPC pending between state changes, and `IdleInterceptor` suppresses idle
shutdown while a request is active. EOF, explicit stop and fatal RPC errors
cancel this subscription; the watchdog remains finite after the stream
closes. Unsupported engines retain the periodic status path. Neither path
requests display pixels. The H10 live subscription received five initial
state messages; a controlled player crash canceled the old stream, the old
Python process exited, and the replacement player subscribed successfully
against the same engine and guest boot. Actual forced host sleep/wake was
not performed in this validation.

The measurement observer accepts an unchanged metrics snapshot only when an
explicit, session-fenced activity report proves all nine workload runs have
completed. Active workloads retain the five-second freshness requirement.
An idle snapshot does not create new frames or presentation timestamps.
Visibility coverage is recorded separately; occluded intervals cannot prove
a controlled foreground display comparison.

## Guest RAM reclaim via virtio-balloon (capability only)

Static inspection found that the Android Engine's QEMU source contains a real
`virtio-balloon-pci` device, the `deflate-on-oom` property, and QMP
`query-balloon`/`balloon` commands. The device is compiled into QEMU through
`external/qemu/hw/virtio/Makefile.objs`, registered in
`external/qemu/qdev-monitor.c`, and implemented in
`external/qemu/hw/virtio/virtio-balloon.c`. The candidate Android 16
`kernel-ranchu` also contains embedded configuration with
`CONFIG_MEMORY_BALLOON=y`, `CONFIG_VIRTIO_PCI=m`, and
`CONFIG_VIRTIO_BALLOON=m`. These are static capabilities only; they do not
prove that a guest module is packaged and loaded, that a balloon device is
present, or that a guest has returned any pages.

The current ranchu launch does not add a balloon device. The Android Engine's
device assembly adds input, serial, RNG, GPU, network and other devices, but no
`virtio-balloon-pci`; the candidate-07 launch receipt likewise contains
`-gpu host` and no balloon `-device` argument. The host settings catalog
intentionally marks `guest_memory_ballooning` as `configOnly` and says that this
version cannot apply it to Android. Keep the setting disabled in production
behavior until the complete guest/host path is implemented and measured.

The Cuttlefish QEMU backend is a useful source reference because it explicitly
adds `virtio-balloon-pci-non-transitional,id=balloon0` and ships a matching
seccomp policy. That is a separate Cuttlefish VM path, not evidence that the
ranchu Android Engine has the same integration.

Any future balloon work must remain a private opt-in experiment. The smallest
candidate is a session-local balloon device with `deflate-on-oom=on`, initially
reclaiming only 128--256 MiB. Acceptance requires QMP `query-balloon` and
guest-stat evidence, host physical-footprint samples, guest memory-pressure
samples, and the existing root/GMS/Play Store/Host GPU/zero-copy checks. The
comparison must also record frame-time p95/p99, dropped frames, GPU errors,
LMK/ANR events and game login stability. Ballooning asks the guest driver to
return eligible guest pages; it does not arbitrarily reclaim pinned GPU/DMA
storage. The relevant performance risk is indirect memory pressure, page
faults, reallocation and latency spikes, so no GPU-coherency failure should be
claimed without a reproducing trace.

Evidence used for this boundary: `Sources/OrbitApp/Resources/settings-catalog.json`
(`guest_memory_ballooning`), `Sources/EmulatorPlatform/AndroidRuntime.swift`
(`hw.ramSize` and the managed image contract), the candidate-07 startup receipt,
the Android Engine QEMU source noted above, and the Cuttlefish QEMU manager
reference. A source string or kernel configuration is not a runtime acceptance
receipt.

## Validation checkpoint: 20 October 2026, H10 / composed new0016

The private candidate-08 completed all nine 60-second GPU workload windows
(five seconds of warm-up each), plus the full 900-second observer/resource
window. All four measurement processes exited successfully. The frozen native
transport reports `iosurface`, zero CPU pixel-copy bytes, zero display-upload
bytes and zero fallbacks. The separate diagnostic verified 19 distinct pixel
barcodes across three bursts and an unchanged held surface while three other
surfaces advanced. The engine remained on ANGLE Metal / Apple M3 Pro.

The observed median draw-entry rates for shader iterations 0, 32 and 512 were
233.43, 231.90 and 120.27 entries per scheduled second respectively. These are
synthetic workload throughput observations, not game FPS or physical scanout.
The observer recorded 373 visible and 78 occluded samples. Four workload
intervals included occlusion, so the controlled-display gate is incomplete.
The phase is not an accepted foreground A/B comparison.

The fresh baseline-02 passed its startup and 19-frame legacy PNG correctness
checks. Its workload process then failed during run eight because the old
runner decoded the entire macOS `ps` table as UTF-8 and encountered malformed
bytes in an unrelated process row. The original partial workload document and
trace are retained unchanged; the measurement receipt records failure. The
runner now parses process rows as bytes, ignores malformed unrelated rows,
and fails closed if the selected player's row is malformed. Thirteen focused
runner tests and its self-test passed after the fix. The corrected full live
workload has not yet been rerun.

The Mac subsequently reported its screen locked. No foreground comparison,
RAM-reduction claim, production-acceptance marker, or canonical installation
was inferred from these results. The owned benchmark APK was removed, the
private VM was stopped through its nonce/epoch-fenced instance channel, and
the private player and temporary keep-awake helper were stopped. The temporary
validation app registration was removed; private packages and evidence remain
available for a fresh paired run after the Mac is unlocked.

Evidence root:
`~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/`.
The candidate analysis is `reports/candidate-08/measurement-01/final-analysis.json`;
the baseline failure is `reports/baseline-02/measurement-01/failure-explanation.json`.
`current-work.json` records the next-run requirements and cleanup state.

## Paired validation checkpoint: 20 October 2026, baseline-04 versus candidate-11

The completed paired run used the same workload contract: three 60-second GPU
shader workloads at iterations 0, 32 and 512, five seconds of warm-up per run,
240 FPS guest target, 120 FPS host capture request, and three repeats. Both
phases ran for approximately 900 seconds, produced 451 visible observer
samples, covered all 9/9 workload intervals without occluded or unknown
samples, and completed all four roles with return code 0. The visibility gate
therefore makes the pair eligible for a controlled display comparison. Its
scope remains window visibility; it does not establish panel refresh or
physical scanout.

The candidate's native correctness gate passed independently: 19 valid frames
across three bursts, a held lease that stayed unchanged while three competing
frames advanced, zero marker failures, and a passed full-lease lifecycle gate.
That diagnostic readback was excluded from performance timing. The native
transport remained `iosurface` with zero CPU pixel-copy bytes, zero display
upload bytes, zero transport fallbacks, and no frozen Metal or IOSurface
transport errors. The implementation boundary remains one GPU blit into the
IOSurface-backed producer surface; these counters do not claim that every GPU
copy in the system has disappeared.

The active-workload p50 values below are process point samples, reported in
baseline-to-candidate order:

| Metric | baseline-04 | candidate-11 |
| --- | ---: | ---: |
| Player CPU | 13.1% | 7.7% |
| Runtime bridge Python CPU | 7.9% | 0.0% |
| QEMU CPU | 172.1% | 141.9% |
| Player physical footprint | 282.660 MB | 303.059 MB |
| QEMU physical footprint | 7,982.457 MB | 7,723.622 MB |
| Runtime bridge Python physical footprint | 30.802 MB | 28.623 MB |
| Player RSS | 79,440 KiB | 36,976 KiB |

The resource report explicitly forbids a process sum or host-total claim;
shared IOSurface attribution may overlap. The disk cleanup between these
phases also limits causal interpretation of the CPU and RAM deltas. The
values are evidence for this paired checkpoint, not proof that the native
transport reduced total machine memory.

The synthetic GPU shader draw-entry p50 changed as follows:

| Shader iterations | baseline-04 | candidate-11 |
| ---: | ---: | ---: |
| 0 | 212.7833 | 232.7333 |
| 32 | 217.3500 | 232.3833 |
| 512 | 90.9167 | 119.2000 |

These are draw-entry stage observations, not game FPS. An offline review of
the active run intervals found about 112.34 valid presentation callbacks per
second in the baseline and 112.01 in the candidate. These estimates include
the recorded warm-up intervals and use observer samples about two seconds
apart; they are not physical scanout measurements.

The unique-sequence estimates were 111.65/s and 81.58/s respectively. Legacy
increments its sequence after every raw capture, while native preserves the
producer's content sequence when redrawing an unchanged surface. Those
counters therefore do not establish a directly comparable content-FPS
regression. Native producer freshness under heavy load remains a follow-up:
instrument guest content markers through producer submission, surface import
and presentation, rather than treating repeated legacy captures as new
content. This checkpoint does not claim 240 game FPS, 240 physical refreshes,
or any physical scanout rate.

Candidate-09 was excluded before measurement because the managed launcher did
not transition to the exact manifest-bound QEMU within its ownership fence;
the cause was not established. Candidate-10 was excluded at preboot because
the disk had 14,197.53 MB available while userdata creation required
19,660.80 MB. Before candidate-11, eleven stopped disposable test overlays
owned by the validation run were removed. The reports, source, packages and
canonical userdata were preserved; the cleanup receipt recorded about 35.3 GB
available afterward. This environmental change is why the CPU and RAM deltas
must remain observational rather than causal.

After the acceptance gates passed, the package was promoted without changing
the measured backend or guest inventory and installed in the local canonical
location. The installed manifest digest is
`284b6958ebfc9ef1b9701cfec641395b0865026626e79d2645c6def4a52a5cec`.
H10's manager and Python bridge were installed with their measured executable
and source digests. The previous app and system package were retained. A cold
APFS clone of both instances was made first; full userdata SHA-256 digests
matched the originals.

The primary canonical instance then booted through the normal manager Start
button with no IOSurface override in either host process. Its package-derived
native capability was verified, the live bridge used `--transport iosurface`,
and the engine reported `ANGLE Metal Renderer: Apple M3 Pro` and an enabled
IOSurface transport. Actual Android Home was inspected. Root UID 0 and the
Play Store, GMS and Liên Quân package presence were verified. The regenerated
child's normalized executable matched the measured H10 payload, and manager
and child passed strict deep code-signature verification. The second instance
was backed up but was not boot-tested in this checkpoint.

No Liên Quân/game workload, physical-240-FPS test, Play Integrity acceptance,
or forced host sleep/wake test was performed. Package presence does not prove
account sign-in or service acceptance. The reports preserve the exact session
and comparison context:

- [baseline-04 final analysis](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/reports/baseline-04/measurement-01/final-analysis.json)
- [candidate-11 final analysis](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/reports/candidate-11/measurement-01/final-analysis.json)
- [formal paired comparison](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/reports/candidate-11/formal-ab-comparison.json)
- [comparison context and environment record](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/reports/candidate-11/comparison-context.json)
- [active presentation review](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/reports/candidate-11/active-presentation-review.json)
- [canonical normal-start verification](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/canonical-normal-native-verification.json)
- [canonical code identity](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/canonical-code-identity.json)
- [cold backup verification](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/canonical-before-native-production-receipt.json)
- [native correctness verification](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/reports/candidate-11/measurement-01/native-held-01/iosurface-correctness-verification.json)
- [candidate-09 startup exclusion](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/reports/candidate-09/startup-exclusion.json), [candidate-10 disk-capacity exclusion](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/reports/candidate-10/startup-exclusion.json), and [disposable-overlay cleanup receipt](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261020/iosurface-transport/retired-private-test-disks-20261020T1642.json)
# Host046 / Home0919 bounded workloads — 25 October 2026

The fresh disposable `35DFB36D-40D6-498A-BA16-C2CFC6D0AA85` session ran
five workloads at 1600 × 900 with 4 guest CPU cores, 4096 MB guest memory,
Host GPU and a requested Android target of 240 Hz. Each workload had a
5-second warmup and a 30-second measurement. Other user applications were
left running. These are observations under that background load, not a
controlled comparison with another emulator or native macOS.

| Workload | Measured count in 30 seconds | Measurement meaning |
| --- | ---: | --- |
| Scroll | 1,792 / 59.73 per second | Android Window FrameMetrics callbacks |
| GLES async, 0 iterations | 7,184 / 239.47 per second | Draw entries and asynchronous submissions |
| GLES async, 128 iterations | 7,161 / 238.70 per second | Draw entries and asynchronous submissions |
| GLES async, 512 iterations | 4,047 / 134.90 per second | Draw entries and asynchronous submissions |
| GLES sync, 128 iterations | 7,175 / 239.17 per second | Draw entries and wall completions through glFinish |

The four GLES workloads reported zero GL errors. The active renderer was
ANGLE Metal on Apple M3 Pro. Host samples covering the workloads reported
IOSurface transport, visible player windows, zero CPU pixel-copy bytes,
zero staging bytes, zero Metal errors and no observed transport/software
fallback. The sampled engine RSS ranged from 311,360 to 1,703,456 KiB;
the player ranged from 26,272 to 50,512 KiB. RSS is not a private-footprint
or peak-memory measurement.

Guest throughput and host presentation remain separate measurements. Host
unique-content presentation counter rates were about 96–98 per second in
the lighter GLES runs, about 61 in the 512-iteration run, and about 56 in the
scroll run. Those rates use one-second sampler boundaries around each
whole run, including warmup and launcher/teardown gaps. They are not the
probe's exact 30-second measurement window or physical panel scanout FPS.
Repeated Metal presentations are counted separately from unique content.
Neither the approximately 239/s guest result nor the host counters establish
240 FPS gameplay or native-macOS equivalence.

The immutable aggregate is
`QA/host036-normal-v2-20261024/Metrics-home0919-host046/performance-probe-five-workloads-20261025/final-runtime-report-v2-20261025.json`
with SHA-256
`79e7757737ce337136766aa915c53f84a936e49fab7aad653bc1af00dac26945`.
Its completed host-sampler snapshot has 1,187 valid rows and SHA-256
`607484db6d8461eb3247f1d8b2c63fc16fc489ce8369a0433ebf73a38de39faf`.
The report binds the host process, engine, boot, session, APK, raw samples
and renderer. Home was the explicit host-provisioned 0.9.19 APK on the full
Home0919 system image; this does not certify the different APK bytes embedded
in the AOSP image. Home 0.9.20 first-touch repair is a subsequent candidate
and was not part of these measurements.

## Host046 memory ledger snapshot, 25 October 2026

A later point sample of the same disposable Host046 session used macOS
`footprint` for player PID 74083 and engine PID 74108. This session had already
run the five performance workloads and the density/font-scale UI checks; it
was not a clean-boot memory baseline.

| Kernel-ledger field | First snapshot | Category snapshot |
| --- | ---: | ---: |
| Engine `auxiliary.phys_footprint` | 9,351,274,848 bytes | 9,524,617,616 bytes |
| Player `auxiliary.phys_footprint` | 317,900,120 bytes | 432,440,664 bytes |
| Engine lifetime peak | 9,682,575,832 bytes | 9,682,575,832 bytes |
| Player lifetime peak | 4,824,699,224 bytes | 4,824,699,224 bytes |

These fields describe kernel memory accounting, including graphics and
compressed/swapped allocations. They are separate from RSS, resident malloc,
and the report's `footprint` field. Do not add those views together or sum
process values into a claim about total machine RAM. In the category report,
`swapped` is a subset of `dirty`, so it must not be added to the dirty column.
The lifetime peaks do not identify which earlier operation caused them.

The shared IOSurface category was 17,301,504 bytes, consistent with three
1600 × 900 RGBA producer slots (17,280,000 pixel bytes plus allocation
rounding). The engine also had substantial guest backing and graphics
accounting. The snapshot does not isolate a leak, establish a RAM reduction,
or distinguish a stable graphics working set from resources retained after
workload changes. A controlled clean-boot/idle/workload/restart comparison
with Host GPU unchanged remains necessary.

The reports are under
`QA/host036-normal-v2-20261024/Metrics-home0920-host046/`:
`host046-current-physical-footprint-20261025.json` has SHA-256
`23fd68e01350441564a4773f1dc2dffd287a57c5af6898550693d6d7d764eff9`;
`host046-current-memory-categories-20261025.json` has SHA-256
`06b73962e7ee3bdf2abef29a735e403063efadbdf903fb736542298ad48f92cc`.

## Native cadence source checkpoint, 25 October 2026

Commit `e64e01bbdb5d10b6ea791039935123846861c03f` separates the configured
Android target, the current player window's advertised screen maximum,
native IOSurface request target and compatibility-capture ceiling. The
periodic native worker reads a locked per-window snapshot between requests;
screen changes do not restart the transport or complete an in-flight lease.
This is a source integration with focused tests and independent review,
awaiting Host048 runtime measurement.

When `MEOMEOPLAYER_SURFACE_METRICS_PATH` is enabled, the existing asynchronous
surface report includes `nativeRequestTelemetry`: actual periodic request
count, empty/frame responses, first/latest monotonic request starts and
`nativeRequestHz`. One-shot current-frame requests are excluded. State is
bounded and reports are coalesced at most once per second. No pixels are
included. A generation fence prevents a transport retained by an old frame
lease from overwriting the newer transport's report for the same path.

`nativeRequestHz` spans the whole transport lifetime, while the target fields
show the latest cadence. Keep the window on one screen for a measurement
interval; a cumulative rate immediately after a screen change combines both
segments. Request rate, accepted-frame rate, drawable presentation and panel
scanout remain separate measurements. The compatibility helper's
`requested_fps` is not native request telemetry.

Apple defines
[`NSScreen.maximumFramesPerSecond`](https://developer.apple.com/documentation/appkit/nsscreen/maximumframespersecond)
as a screen capability. Its value does not prove the current refresh rate.
Apple's
[Metal render-loop reference](https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/presenting-metal-drawables/references/render-loop-detail.md)
refreshes pacing when the window's screen changes. This implementation keeps
its existing event-driven Metal view and measures the periodic IOSurface
request path before considering a different presentation loop.

## Host048 first native cadence measurement, 25 October 2026

The frozen Host048 application at `e64e01bb` ran in the disposable B36
instance, using the accepted GPU0041 backend and the platform-signed Home
0.9.21 update. The old QA engine and player were stopped before this launch.
The new engine PID was 32316 and player PID 32287, with session epoch
`D85E0839-B77C-4BDA-891E-31CBDA28B3B6`. The primary user instance was unchanged.

The actual window reported a screen maximum of 120 FPS. Telemetry retained
the Android target of 240, selected a native request target of 120 and kept
the compatibility-capture ceiling at 60. A GPU-async workload with 128 shader
iterations completed its 60-second measurement at 1600 by 900, recording
14,311 draw submissions (238.52 per requested measurement second) and zero
GL errors. Submissions do not establish completed GPU frames or game FPS.

A separate 25-snapshot host observation fell inside that workload. Counter
deltas over approximately 23.835 seconds measured:

| Observation | Rate or value |
| --- | ---: |
| Periodic native request starts | 113.07 per second |
| Native frame responses | 108.87 per second |
| Metal unique-content presentation callbacks | 105.64 per second |
| All Metal presentation callbacks, including repeated content | 118.77 per second |
| CPU pixel bytes copied / staging bytes | 0 / 0 |
| Three IOSurface bindings | 17,280,000 bytes |

The window was visible at both measurement boundaries. The segment added no
transport or Metal errors. The surface report already contained two startup
request errors, which remain recorded; this is not a zero-error lifetime
claim. These callback rates do not establish physical panel scanout, resize
smoothness, multi-screen behavior or 240 FPS gameplay. A longer nine-workload
campaign was started separately and is not accepted by this short result.

Raw receipts and the derived counter calculation are under
`QA/host036-normal-v2-20261024/Metrics-host048-native-cadence-20261025/`:
`performance-async128-60s`, `surface-metal-workload-samples-25s.jsonl` and
`first-workload-derived-receipt.json`. The first observer attempt failed
before sampling because it only searched the canonical instance directory;
its failure receipt is retained. Commit `9fdf099` adds an explicit, fenced
player-bundle argument for the isolated fixture rather than changing its
canonical default.

The clean-restart idle point measured current physical footprint of
6,286,465,840 bytes for the engine and 145,543,584 bytes for the player.
Their simultaneous RSS values were 873,552 KiB and 54,432 KiB. This is a
single accounting sample, not a peak, a resident-RAM total or a matched RAM
reduction comparison with the previous long-lived session.

### Completed Host048 900-second observation

The subsequent observer completed 900.0596 seconds with 901 observations and
an unchanged player PID, engine PID and session epoch. All nine owned
workloads completed: three scroll runs and three runs each of GPU-async at
0 and 128 shader iterations, with five seconds of warmup and 90 seconds of
measurement per run. The workload runner and observer both exited zero.

Across the observer, the Metal report remained visible, with zero errors,
zero drawable-unavailable events, zero exhausted retries and a constant
17,280,000-byte allocation. The preserved final raw report has IOSurface
upload mode, generation 3, CPU pixel bytes copied zero and staging bytes
zero. The final surface report retains the two startup errors already
recorded above and no acknowledgement failures. Its final idle metrics are
explicitly marked as a recorded idle snapshot after all nine workloads
completed; they are not fabricated fresh-rendering samples.

| Workload | Repeat 1 | Repeat 2 | Repeat 3 | Unit |
| --- | ---: | ---: | ---: | --- |
| Scroll | 59.29 | 59.97 | 58.57 | FrameMetrics callbacks per measurement second |
| GPU-async, 0 iterations | 237.80 | 59.81 | 229.52 | Draw submissions per measurement second |
| GPU-async, 128 iterations | 234.96 | 232.92 | 225.09 | Draw submissions per measurement second |

The GPU-async repeat near 60 submissions per second is a retained pacing outlier requiring
investigation. The other rates do not make this a 240 FPS gameplay result.
No physical scanout or GPU completion rate is inferred from submissions.

Current physical-footprint samples were bounded in this observation:

| Process | First | Median | Sampled maximum | Last | Unit |
| --- | ---: | ---: | ---: | ---: | --- |
| Engine | 6,413,818,648 | 6,580,558,664 | 6,842,784,656 | 6,483,532,616 | bytes |
| Player | 146,149,792 | 260,149,664 | 265,179,552 | 147,231,136 | bytes |

This population does not show monotonically increasing footprint. It does
not establish the cause of the older 9.52 GB snapshot or a reduction in
resident RAM. The raw observer SHA-256 is
`b47dd4298c79ffce43c8fc57b12f52426e98e3ffa77ee4e8c32089994cbbd922`;
the workload receipt SHA-256 is
`297783b47bb774ed944b8d2ece61ebe284da25e864fde8468874c7b05ceaaf95`.
`long-soak-derived-receipt.json` and
`long-soak-final-metrics-index.json` retain the calculations and final raw
metrics hashes in the same QA directory.

### Separate host editor crash after the completed observation

After the observer and all workloads had completed, cancelling an unsaved
Pinch control caused player PID 32287 to exit with SIGTRAP (exit 133). The
crash PC symbolicates to the frozen Host048
`GameControlsEditorView.binding(at:keyPath:)` getter at line 504. Engine PID
32316 survived. The actual screenshot, crash report, steps and symbolication
are preserved under
`QA/host036-normal-v2-20261024/host048-control-cancel-crash-20261025/`.
The QA library still contained the device; the temporary “Device unavailable”
window came from automatic relaunch without the QA store environment.

Launching with the explicit QA environment reattached the owned engine with
a new epoch. A native Stop then shut it down cleanly before a separate fresh
SystemUI campaign. At that checkpoint, the editor crash remained an open host acceptance
blocker. The completed GPU observation does not establish blanket player
stability. The Host049 reproduction below records the subsequent repair.


### Host049 editor and normal input verification

Host049 was built from frozen commit `8bcb3151d84d9d0e824e1b7344c06cd94e910a8a`
with the macOS 27 SDK, Home 0.9.21 and Root 0.5.10. It is a development ad hoc
build, with no notarization claim. The QA manager generated a distinct child
bundle for the existing QA UUID; it did not replace the primary library.

The actual previously crashing sequence was repeated: select Scroll, use
keyboard Down to select Pinch, place a draft, change its trigger to Keyboard,
change it back to Pinch, then Cancel. Player PID 62225 and engine PID 62275
survived on the same epoch. Reopening the editor showed no placed draft and
a disabled Save action. The settled Keyboard inspector disabled Save when
no key was selected; native Pinch omitted the unused Scale and Duration
fields. Actual normal, empty/invalid and keyboard-selection captures are
retained under `QA/host036-normal-v2-20261024/host-captures/host049-*`.
The exact bounded reproduction is recorded in
`host049-controls-runtime-20261025/cancel-regression-receipt.json`.

A separate app-scoped QA profile was then created through the editor, and Q
was recorded as a physical key for Pinch. The owned Android TouchReceiptProbe
received three complete two-contact down/up cycles. A two-contact macro
completed normally; Stop released both contacts during a configured
30-second hold after about 14.54 seconds; a subsequent macro at different
coordinates also completed. The guest's actual MotionEvent receipt ended
with no active contact. The final JSONL SHA-256 is
`2dd10db2a3d56ff444bba5a446559041ebfe02287c3f636aea8726c8e2541a0c`.
The probe APK was hash-checked against the installed package before owned
uninstall, and absence was confirmed. No account or unrelated package was
changed.

These observations validate normal lifecycle operations and the concrete
Cancel regression. They do not validate physical trackpad magnification,
continuous pinch trajectories (the probe omits moves), injected transport
failures, or a deterministic Stop/Start race. Independent source review
found terminal touch/key delivery gaps that remain separate repair and
acceptance work; Host049 is not a production-promotion verdict.

### GPU0042 first boot and bounded request-lifecycle check

The new backend compiled from the preserved gfxstream baseline, 14 rebuilt
translation units, nine verified reused objects, and newly fingerprinted
support archives. Old missing archive identities were not claimed to have
been restored. The candidate receipt is SHA-256
`c74816c7064ee6db778fcaa4b3632ddaf81b483b5f6cec7879eb5cdf5b53d6db`;
the signed backend is
`df788ea5b67d9e26b22534a71018eacc15b34dbc55a1934c6422e72637d47d94`.
Signature, load-command, 27-export, dependency and local dynamic-load checks
passed before packaging. These checks alone were not guest acceptance.

The isolated managed-system install preserved GPU0041 as
`MeoMeoAndroid.previous-83092A36-E5FE-4076-B5CF-9ECA3A4925F6.meomeosystem`.
The old QA userdata was not silently rebased: Host049 refused the update
because its compatibility validator did not accept a successor package
containing the historical IOSurface delta. This is retained as a failed
upgrade attempt. Strict successor compatibility is separate source work.

A fresh device was then created with the native manager's **Create Device
from These Settings** action. Device UUID
`803164A9-18AC-4112-8853-2F6EACAE47DE` booted with engine PID 11223 and player
PID 8896. The engine's actual mapped backend path was checked against the
expected GPU0042 hash. Home 0.9.23 was installed and its installed APK bytes
were verified. The boot receipt is
`QA/host036-normal-v2-20261024/Metrics-fresh-gpu0042-host049-20261025/first-boot-and-home0923.json`.

PerformanceProbe APK SHA-256
`02941bc42a9b47863d9db2d30c457d1a15fec226d1a0771b918e70fe8bcc3e18`
contains the bounded display-change reapply policy. The lightweight
GPU-async check completed 7,134 measured submissions over 30 requested
seconds after five seconds of warmup, approximately 237.8 submissions/s.
The probe reported ANGLE Metal on Apple M3 Pro. The host Metal metrics
remained visible with zero errors, zero CPU pixel copies and zero staging
bytes during this bounded check. The raw receipt is
`cadence-smoke-30s.json` in the same directory. An unavailable optional
received-FPS status snapshot points at the canonical store; it is not used
as a substitute for the explicitly bound QA player and Metal metrics.

The nine-workload observation completed 900.072046 seconds with 901 host
observations and nine of nine workloads complete. Player PID 8896, engine
PID 11223 and the runtime epoch remained unchanged; the observer recorded no
failures. Each workload measured 90 seconds after five seconds of warmup.
The three scroll runs recorded 5,348, 5,393 and 5,389 Android FrameMetrics
callbacks. The six GPU runs recorded 21,258, 21,491, 21,401, 21,227, 21,441
and 21,438 draw submissions (128,256 total), approximately 236–239 per second.
All nine runs reported zero GL errors. Callback cadence and submission rate
are separate measurements from physical display FPS.

The associated Metal snapshot recorded zero CPU pixel-copy bytes, display
upload bytes, staging bytes, errors, exhausted retries and drawable-unavailable
events. Its allocation was 17,280,000 bytes. Native request/window maximum
was 120 Hz while the guest target was 240 Hz. Surface-service timeouts were
nonzero and are retained separately from Metal presentation counters. The
runtime capture probe recorded zero capture frames and samples; successful
IOSurface keepalive does not convert that negative result into capture proof.

Engine physical footprint was 8,265,834,656 bytes initially, a median of
8,398,102,664, a maximum observed value of 8,605,950,088 and 8,319,869,088 at
the end. Player footprint ranged up to 288,312,512 bytes during the observer;
a later vmmap summary separately reported a lifetime peak of 4.5G. No RAM
reduction is claimed. The analysis receipt is
`Metrics-fresh-gpu0042-host049-20261025/gpu0042-host049-900s-analysis.json`,
SHA-256 `c6d3faa4cc17a99dfbc49bbf8d05634d083257a2f0c8218ecb3256175bb82339`.
It hashes 115 retained evidence files. This is a fresh QA guest with Host049;
later input repairs are outside that binary. No 240 FPS gameplay, physical
240 Hz scanout or primary rollout is inferred from this bounded result.

### Bounded integrity hashing and Host053 candidate

A native benchmark of four passes over one 256 MiB scratch file reproduced
FileHandle autorelease retention while verifying identical SHA-256 results.
The old read loop reached 1,081,181,432 bytes of peak footprint; placing each
read and digest update in an autorelease pool reached 4,719,096 bytes. These
are bounded benchmark results, not a matched whole-app startup comparison.
Commit `85213e9` applies the pooled streaming helper to managed system,
engine, runtime, upgrade, graphics and native artifact/disk hashing without
skipping integrity checks. Focused integrity tests passed.

Host053 freezes commit `b17d64c` with that repair and strict GPU0042 successor
validation. It built with SDK/minimum macOS 27.0 and verified Home 0.9.23,
Root 0.5.10, Python resources, authored icons and ad-hoc signing. Actual
old-userdata upgrade, startup-footprint and repaired input acceptance remain
separate runtime checks; a successful product build alone does not close them.

### 25 October: Host053 preserved-data boot and cross-UID root acceptance

Host053 (`b17d64c`) regenerated the stopped per-instance app through the native
manager's Settings route, preserving device UUID
`35DFB36D-40D6-498A-BA16-C2CFC6D0AA85`. The existing userdata image and writable
qcow2 kept their inodes; normal boot rewrote the generated config.ini. The
old QA device booted GPU0042 without resetting its data. Engine PID 99582
mapped backend `df788ea5b67d9e26b22534a71018eacc15b34dbc55a1934c6422e72637d47d94`,
and the installed Home APK matched the platform-signed 0.9.23 input.
Shift-Command-A opened the native Controls Editor, and Down changed the
selected tool from Tap to Repeated tap with updated guidance. Actual empty,
normal and keyboard captures are retained. Live border-drag attempts did not
produce a measurable resize, so live-resize acceptance remains unverified.

The first 120 seconds of player sampling contained 473 measurements with a
maximum observed footprint of 212,190,264 bytes. A later vmmap summary reported
217.1M current and lifetime peak, compared with the earlier Host049's separately
recorded 4.5G lifetime peak. These are different runs and userdata histories,
not a matched startup A/B. Engine footprint on reused userdata was later
6,738,484,280 bytes; this further prevents attributing the fresh-AVD 8.4 GB
observation to the GPU backend alone. Receipts are under
`QA/host036-normal-v2-20261024/host053-upgrade-runtime-20261025`.

The owned cross-UID root fixture then passed on boot
`108df69f-7ce4-4ee2-b82e-2c89dfc66d90`, epoch
`DEFDF61F-AB52-486B-B58E-795F40FA033B`. A real MeoMeoRoot consent dialog
appeared and Allow once was activated. Requester UID 10155/PID 7964 obtained
su UID 0 and read exactly 32 authenticated canary bytes from target UID
10154/PID 7985. The returned marker digest matched, target identity remained
stable, streams closed and marker release was confirmed. Both exact run-owned
APK identities were then uninstalled and cleanup passed. The receipt is
`root-crossuid-host053-r5-20261025/run.json`, SHA-256
`94fcdae8f724abfc8a0057784bebf3aee54e094725369a446ec42d36d5c817c1`.
Earlier fixture failures remain preserved: omitted dumpsys signer metadata
blocked R3, and incorrect target JNI symbols prevented R4 from reaching su.
Neither failure was reported as a production root denial.

In that same boot, Google Play's unauthenticated sign-in screen rendered and
WindowManager focus belonged to com.android.vending. Actual host screenshots
of consent, result and Store are retained, with the boot-bound verification
receipt in `host053-root-store-sameboot-20261025`. This verifies the observed
root-consent/cross-UID canary path and Store launch in one session. Google
login, downloading, Play certification, Play Integrity and third-party or
game memory access were not tested by this fixture.

The captures also exposed a separate controls bug: the selected app-scoped
Pinch profile appeared on Home and unrelated apps. Source inspection traced
this to the arbitrary selected-profile fallback in ControlProfilesStore.
The fix and packaged app-switching regression remain active work; the root
and Store observations do not close that controls gate.


### Fresh 022 guest: native IOSurface pixel and held-lease check

An intermediate Host056/GPU0042 session on the freshly built 022 guest
passed the native diagnostic v3 check: 19 valid frames with 19 distinct
barcodes, zero marker failures, and a held frame unchanged before ACK while
three competing frames were produced. The helper checked engine PID 54321
and PID version 4956712 on its exact Mach service. The retained join records
boot `33442d59-5cb1-40b2-8ed1-c5c990ba1de2`, epoch
`5495BD49-7028-4260-984C-EBDDD34FA278`, player PID 54284, package manifest
`f4b73cc39feefad704c1aae2e2558f15f5613fb714db9ef4f80af05b94f02cd0`,
and each native artifact hash. The checker reports full lease lifecycle
passed and marks the readback as diagnostic-only, excluded from timing.

The concurrent 120-second owned GPU probe completed 26,644 Java draw
callbacks (222.03 callbacks/s) at 1600x900, 128 shader iterations and
finish-each-frame, with zero OpenGL errors. Its renderer identified ANGLE
Metal on Apple M3 Pro. This is not a clean performance comparison because
the native diagnostic ran during the workload, and Java callback throughput
is not physical scanout or game FPS. The host window reports a 120 Hz maximum.
The retained metrics snapshot reports IOSurface upload mode, zero CPU pixel
bytes, zero staging bytes, zero Metal errors, zero exhausted retries and zero
unavailable drawables. Whole-session no-frame/timeouts include the preceding
idle and UI inspection periods; they are not discarded or recast as errors.

Evidence is retained in `QA/host056-gpu0042-022-battery-20261025`, under
`native-v3-pixels`, `native-v3-workload-r2`,
`native-v3-current-identity.json` and `native-v3-intermediate-summary.json`.
The owned ordinary-UID probe's exact APK hash and UID were rechecked before
uninstall, and its absence was verified. This intermediate result does not
close the final 900-second workload, clean restart, resize cadence, RAM
comparison, guest visual, or production-default IOSurface gates.
