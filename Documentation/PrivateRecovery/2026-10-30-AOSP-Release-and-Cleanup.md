# AOSP release and cleanup — 30 October 2026

## Distribution

The private alpha release separates the macOS host application from an Android
16/API 36 arm64 AOSP-only system. Google packages, the working Google-enabled
installation, accounts, userdata, snapshots and operator authentication material
are excluded from the release assets. The repository remains private. No new
repository-wide open-source licence is selected by this checkpoint.

The Android system release ID is `aosp-android16-gpu0046-20261030`.
Its manifest SHA-256 is
`3dde68ff380581b6aad1d070519ec66edcae5ff61af6d24e299543920c917837`.
The final ZIP contains 342 members, passes CRC validation, is 896,150,338 bytes,
and has SHA-256
`19ee81f1816377d35d293624a6943d5566a696b981d914d7f96f68c592b3c2de`.

The actual AOSP build `88df80c7-1d55-4a1e-9fb7-1cbd8acc9867` completed
Ninja 6523/6523 with exit code zero. The selected post-build export is v10.
Its bounded distribution audit inspected 154 APKs with Linux AOSP aapt2 and
found no Google APK payloads or core Google package IDs. The factory ext4
userdata traversal inspected nine directories and 17 entries, found no
account/Google paths, and binds the actual userdata hash. The auditor fails
closed on malformed, encrypted, symlinked, aliased or unbounded content.

## Runtime and source correspondence

The curated v3 host preserves the GPU0046 QEMU/gfxstream and ANGLE Metal path.
It omits Qt GUI runtime, unused x86 firmware, developer Vulkan layers and
software renderers. The retained Vulkan loader is built from Vulkan-Loader
v1.4.344 and Vulkan-Headers v1.4.344 source. This is incremental curation of
the existing GPU0046 build, not a clean rebuild of the complete host engine.

The packaged ADB is source-built, SHA-256
`8687a19a6138745b8f367eb513866618ba3e818cfac7b429d508457edd0419f4`.
Cold launches initially exceeded the ten-second server deadline. A process
sample placed 763/765 samples in dyld segment mapping before ADB main; this
was not an ADB readiness, pipe or GPU failure. The runtime now performs a
bounded version preflight on the exact selected ADB before the unchanged
server ACK deadline. Its child server selects the native macOS USB backend
and a private loopback endpoint. There is no SDK ADB fallback.

The release accompanies the runtime with Android userspace, exact CI 13996879
kernel/module sources, ADB/dependency sources, host engine/codec/tool sources,
MoltenVK and Vulkan loader sources, component notices, and WebView materials.
The complete official Chromium 134.0.6998.135 source archive is supplied in
four parts, each below the GitHub asset size limit. Its concatenated SHA-256 is
`f9b443d27a1a4f5591f26c5260cb8ffa788f0718fe555ee62bbce9b5f7b78732`.
The compact WebView materials describe exact DEPS pins, reassembly, source
coverage, static FFmpeg linkage and rebuild/relink limits. No independent
Chromium rebuild, bit-identical reproduction or legal certification is claimed.

## Verification

The macOS release application was rebuilt at code revision `32b7071` for arm64,
minimum macOS 27.0 and SDK 27.0. Deep strict code-signature verification,
RuntimeBridge validation and Android app-resource validation passed. The app
is ad-hoc signed and not notarized. The new host archive SHA-256 is
`9cc26457774da9bb257c25c6c4c8253a24d6fcf3cb9f0aa69d06741fc7687126`.
No macOS host UI was changed in this release work. The static UI policy check
passed across 30 host Swift files; that check does not prove visual quality or
accessibility acceptance.

Four focused ADB startup/environment tests passed. The managed packaging suite
ran 250 tests successfully with one conditional skip. A historical test fixture
that depended on an obsolete external QA directory was made self-contained;
its ten negative/positive gates remain intact.

Fresh disposable Android acceptance observed root UID 0, absence of the three
Google core packages, ANGLE Metal on Apple M3 Pro, live shared-memory frames,
browser launch/navigation, Home/Back/Recents input, notifications and Quick
Settings. Actual WMS rotation changed and was restored, with fresh raw frames.
MMAP images remain in physical natural orientation: they are not host-window
screenshots and their dimensions must not be confused with rotated logical
presentation. The test also changed/restored density and font scale and
exercised DPI 120, DPI 640, 200% font, and DPI 640 with 200% font. These bounded
profiles do not establish acceptance on every possible hardware configuration.

The final fresh-runtime receipt passed 180 health samples over its requested
900-second observation window, exited normally with status zero, and removed
its own disposable runtime. Four GPU runs completed: each measured 120 seconds
after ten seconds of warmup, with the same session and boot ID and zero GL
errors. The GLES invalidation probe passed 16 regular cases and explicitly
skipped two unsupported extension cases. All installed probes were removed.
The roughly 60 Hz callback results describe draw callbacks, not physical FPS;
GPU timer samples and host CPU/RSS measurements were unavailable in this run.

Visual inspection is **partial**, not a full acceptance. Eleven settled Android
screencap images and one inspected RuntimeBridge MMAP Recents frame accompany
the release. Quick Settings still clips content at 1600×900, DPI 640 and font
scale 2.0. That combined profile is not visually accepted. The supplementary
ADB virtual keyevent 187 probe also did not foreground Recents; the actual
host RuntimeBridge AppSwitch path did, and its real frame is retained.
Density/font settings were restored exactly after the supplementary capture.
These limits are recorded in `AOSP-VALIDATION.zip` and the private alpha notes.
No physical 240 FPS, native-speed parity, zero-copy transport, full host-window
resize acceptance or general Play Integrity result is claimed.

## Protected local installation and cleanup

A read-only preservation check at 21:29:22 UTC on 29 October verified the
installed manager executable, canonical Google-system manifest and two input
proof sidecars against their starting hashes. The original session and engine
PID remained alive, root returned UID 0, and Play Store, Google Play services
and Google Services Framework remained installed. Userdata was not reset.

The first two cleanup passes retired 78 exact obsolete QA, staging, app and
cache targets and measured 11,360,825,344 bytes reclaimed. A subsequent pass
removed three superseded post-build exports after retaining 144 compact
evidence files, reclaiming another 14,360,858,624 bytes. The bounded combined
measurement is 25,721,683,968 bytes (about 25.72 GB) across 81 targets; it is
not a claim about net Mac free space after new build outputs are written.

The final AOSP package, source inputs, compact logs/results, current installed
Google package, active userdata, canonical input proofs and one GPU0045
rollback are retained. Only explicitly identified obsolete project outputs
were deleted. The dedicated Azure builder was confirmed deallocated after all final outputs
were retained. Its temporary operator SSH rule was removed. Source/cache disks
remain available for a future build. Three stale source-ADB QA servers were
also stopped after verifying each exact executable and private listener.
