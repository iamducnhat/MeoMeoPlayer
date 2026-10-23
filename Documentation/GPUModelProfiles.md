# GPU model profiles

Status: final GPU0041 default, Custom, Ultra and empty-vendor component checks passed; Host026 Custom passed six asynchronous GLES workloads and bounded native IOSurface/Metal presentation; primary rollout and the full profile/snapshot matrix remain pending, 23 October 2026.

The Device settings pane separates the GPU name reported to Android OpenGL ES
apps from the graphics backend selected in Performance. Host GPU continues to
render through the real Mac ANGLE/Metal path. Selecting an Adreno, Mali or
Xclipse name changes the requested compatibility identity. It does not create
that physical GPU or increase the backend's supported API, extensions or limits.

## Device settings

The native grouped form provides Actual Host GPU, Low, Medium, High, Ultra and
Custom. Preset modes show a model picker restricted to that group. Explicit
defaults are Adreno 610, 650, 740 and 850 respectively. The groups organize the
identity catalog; they are not measured performance levels for this Mac.
Custom accepts a model and an optional vendor. An empty custom vendor retains
the engine's actual vendor string.

Old device profiles decode to automatic and preserve the previous renderer.
Changing a GPU profile requires a stopped device. The renderer backend remains
a separate configuration value. Profiles do not inherit a phone preset's GPU.

Custom names must be printable UTF-8: renderer at most 255 bytes and vendor at
most 128 bytes after trimming. NUL, controls and line breaks are rejected.
Inactive custom values can remain saved while automatic or a preset is selected.
Their presence does not request an override.

## Runtime boundary

The guest EGL encoder obtains cached GL_VENDOR and GL_RENDERER strings through
rcGetGLString. This render-control response is the intended override boundary.
Changing only a host ANGLE renderer string would mix backend detection with the
guest-facing identity and could miss the guest cache.

The new engine contract uses per-instance process environment values:

- MEOMEOPLAYER_GUEST_GPU_RENDERER
- MEOMEOPLAYER_GUEST_GPU_VENDOR

Only these two OpenGL ES strings may change. GL_VERSION, GL_EXTENSIONS, shader
precision, formats, feature bits and numeric limits continue to come from the
real backend. Vulkan properties remain unchanged. A selected profile must not
be presented as an observed Vulkan device name.

Automatic must mask inherited override variables. A selected override requires
the Host GPU backend and a compatible engine declaration. An older engine must
fail with an actionable message before launch instead of ignoring the profile.
Explicit profiles use `-no-snapshot`, disabling snapshot loading and saving.
When returning to automatic, a mismatched applied profile fingerprint forces
`-no-snapshot-load`. Legacy automatic profiles preserve their previous Quick
Boot behavior. None of these transitions wipe userdata.

## Catalog sources

Catalog date: 23 October 2026. Renderer labels are compatibility presets, not
captured OEM driver fingerprints. Preset names do not copy a device's driver
version, extension list, IDs or attestation data.

- [MuMu Mac device settings](https://www.mumuplayer.com/help/mac/multi-instance.html)
  documents Low/Medium/High and custom GPU model selection. This is the behavior
  reference, not evidence about its proprietary implementation.
- [Qualcomm's Adreno 850 kernel patch](https://lists.openwall.net/linux-kernel/2026/09/23/1404),
  authored by Qualcomm on 23 September 2026, identifies A850 and its relation to
  A840. The preset uses the conventional Adreno renderer-name format.
- [MediaTek Dimensity 9600 Pro](https://www.mediatek.com/products/smartphones/mediatek-dimensity-9600-pro)
  lists Arm Mali-G2 Ultra NX.
- [MediaTek Dimensity 9500](https://www.mediatek.com/products/smartphones/mediatek-dimensity-9500)
  lists Arm Mali-G1 Ultra MC12.
- [Samsung Exynos 2600](https://semiconductor.samsung.com/processor/mobile-processor/exynos-2600/)
  identifies Xclipse 960.

A source update can add a new label without enabling unsupported graphics
features. Unconfirmed model numbers must not enter the catalog as official facts.

## Verification boundaries

The GPU-specific focused XCTest bundle passed 20 tests with zero failures,
including every tier's default being selectable and valid, legacy decoding,
Custom validation, marker/backend/hash checks, inherited environment clearing,
and snapshot transitions. The combined Host024 focused run passed 36 tests:
8 GPU-profile, 8 graphics-policy, 4 runtime, 3 managed-system-access, 8
navigation-policy, and 5 ADB-root tests. The macOS host app built with the
macOS 27 SDK. Actual before screenshots cover normal, validation-error and
keyboard states in the isolated no-system Host021 fixture. After screenshots
cover the native menu, Medium, Ultra, Custom validation error and keyboard
focus. Medium and Custom both saved and reopened; JSON readback changed only
`gpuProfile` in configuration and kept all identity fields unchanged. The
isolated fixture was returned to automatic and the QA app was quit. The actual
UI record is outside the repository at
`qa/gpu-model-20261023/actual-ui-validation.json` in the local evidence root.

VoiceOver, Full Keyboard Access, light mode and Increase Contrast were not
validated. Sky's grouped static GPU-name accessibility text sometimes retained
a prior value until reopening, while screenshots showed the current value.
An Escape from an open model picker closed Settings; a QA restart was needed
before reopening through Sky. These observations remain follow-up items rather
than claims of complete accessibility/window-lifecycle acceptance.

The native `rcGetGLString` translation unit compiled and the probe using its
shared production helper passed. The source patch dry-run passed. The final
GPU0041 adapter link passed with the macOS 27 SDK, exact 27-symbol export set,
`dlsym`/RTLD_NOW loading, strict ad-hoc code-sign verification, and
`@loader_path` relocation without the shared AEMU runtime. The final signed
arm64 dylib is
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0041-guest-gpu-model-20261023/build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib`,
SHA-256
`ec156299faf5315b758bdb2effbf3012f20496ef662f9e274d5255213ea83437`, with
27 shipped exports. Its renderer-state adapter uses
`gfxstream::host::AddressSpaceGraphicsContext`; the source carries the full
GPL-2.0-only notice. The final artifact retains the source-backed GL-server
layer `441b2321bbfb21e200ca49b61a488e7e7a4a85166de2a9dbb16b23e103c673dd`
and GLES translator layer
`4b98891595fc771a9fbba92bf1d240eae32a8eca24ac35a6356633597c008075`.
The candidate metadata keeps this provenance in `gl_lineage_audit`.

An isolated System0041 QA clone has a capability marker containing the exact
signed `ec156299` library hash. It is scoped to that disposable clone; no
canonical package installation or production promotion has occurred. The
superseded correct-ASG revision did observe the selected identity. The final
retained-lineage default guest run then completed its 30-second workload with
zero GL errors and clean exit. The final Custom guest component run also
completed 30 seconds with zero GL errors and clean exit; its comparison with the
final default passed. The final Ultra run and host GUI application remain open,
so product rollout is still blocked. See [the native candidate
record](../NativeRuntime/AndroidEngine/patches/new0041-guest-gpu-model.md).

Runtime acceptance must read glGetString(GL_VENDOR), GL_RENDERER and GL_VERSION
inside the guest, compare extensions and limits with the default profile, and
verify Host GPU/ANGLE Metal remains selected. GUI controls, profile JSON and
engine capability metadata alone do not prove the app-visible result.

The updated `GuestTools/PerformanceProbe` APK records eleven GLES limit queries
alongside renderer/vendor/version, extension enumeration and EGL configuration.
It is built and signature-verified. A real default-profile run on an APFS-cloned
GPU0039/b629 fixture completed its 30-second workload with zero GL errors. The
guest reported GLES 3.0, 51 indexed extensions, eleven valid limit queries and a
complete EGL configuration. Host logs and the running process's mapped library
paths independently established ANGLE Metal on Apple M3 Pro. This is the
baseline, not a GPU0041 or Custom acceptance result. The disposable engine
exited cleanly; the eight recorded source engine/configuration hashes remained
unchanged after the run. The run is retained locally as
`qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-043019-27b4ea48`.

The superseded correct-ASG GPU0041 component pair is retained for audit at
`qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-053726-9c6c7c26`
and
`qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-053849-68c3cd88`.
The default run covered 30 seconds and the Ultra run 120 seconds. The Ultra
guest reported `Adreno (TM) 850` from `Qualcomm`; comparison passed with 51
indexed extensions, eleven limits, unchanged EGL configuration, zero GL
errors, and clean exit. Those observations belong to the superseded `30f8c48`
revision because its GL server and GLES translator omitted the later retained
layers. They are evidence for the earlier revision, not final acceptance of
`ec156299` or of the Custom runtime path.

The first final-lineage attempt
`qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-054512-17904bdd`
stopped before boot because the host storage guard found about 1 GiB free.
After storage recovery, the final default retry
`qa/gpu-model-20261023/direct-engine-qa/runs/angle-metal-20261023-054822-a82c996a`
booted and completed its 30-second workload with zero GL errors and clean exit.
The first final Custom attempt stopped at the same host storage guard before
GPU initialization; after recovery, the normal 2 GiB guard allowed a Custom
retry to start at 05:52:30. It completed a 30-second workload with zero GL
errors and clean exit, reporting renderer `MeoMeo Custom GPU 2026` and vendor
`MeoMeo QA`. Comparison with the final default passed for all 51 extensions,
eleven limits, and EGL configuration; the receipt is
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/qa/gpu-model-20261023/final0041-custom-comparison.json`.
The final Ultra attempt started at 05:53:54 but stopped at the host storage
guard when free space fell below 1 GiB; no GPU error was recorded and no Ultra
result is accepted. Host GUI application, snapshot behavior, and long-duration
soak remain unverified. The System0041 host SDK clone is staged only and has
not been activated; the original host SDK/data remain untouched.

Host024 revalidated the old GPU0039/b629 runtime after the authority-order fix.
The guest reached Home with ADB UID 0 during the required system checks,
reported `qemu.hw.mainkeys=1`, resolved navigation mode 0 with
`config_showNavigationBar=false`, and reported the managed root broker enabled.
Host Back, Home and Recent were observed through `topResumedActivity`, and the
runtime stopped cleanly before the host app quit. The bounded record is
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/qa/gpu-model-20261023/host024-runtime-validation.json`.
This validates the old engine's startup/navigation/root boundary; it does not
validate a selected GPU profile or the new GPU0041 candidate. The associated
Store capture shows only the unauthenticated sign-in page; no account login,
download, or Play Integrity verdict was tested. The final Custom run used an
explicit vendor; the empty-vendor Custom path remains unverified. Host Settings
application, native surface integration, the final Ultra run, snapshot behavior,
long-duration soak, and final component-paired runs also remain unverified.

A reproducible comparison command for two completed, distinct GPU runs is:

```sh
python3 Scripts/compare-gpu-model-probes.py baseline.json selected.json \
  --expected-renderer 'Adreno (TM) 850' --expected-vendor Qualcomm
```

Omit `--expected-vendor` when testing Custom with an empty vendor; the comparison
then requires the baseline vendor to remain unchanged. Missing measurements,
query errors, truncated extension enumeration, a different API version, or
changed measured limits/EGL configuration cause failure. Four synthetic
self-check cases exercised the comparator's acceptance and rejection paths;
these fixtures are not Android/GPU observations. A passing comparison still
needs separate engine/backend logs and a real Host GPU workload before runtime
acceptance.


## After authorized QA-data cleanup — 23 October 2026

The user explicitly authorized deletion of old agent-created QA guest data,
with logs and measurement results retained. Cleanup removed 58 writable
userdata/cache qcow2 files from 32 old allowlisted QA fixtures. The measured
free-space increase was 36.27 GiB (1.86 to 38.13 GiB). SHA-256 verification
confirmed that all 1,805 inventoried log/result/screenshot/configuration files
remained unchanged. Raw seed images, keys, source packages, backups, the
canonical D53 instance, and the current F/direct-GPU fixtures were preserved.
The local `qa/authorized-cleanup-20261023/cleanup-receipt.json` records scope,
preflight handle/process checks, files removed and preserved evidence hashes.

With the normal storage guard intact, final `ec156299` Ultra completed its
120-second GLES workload and exited with status 0. Run
`angle-metal-20261023-071738-cc7fde6f` reported `Adreno (TM) 850` / `Qualcomm`.
Its comparison against final default passed: 51 extensions, eleven measured
limits and EGL configuration stayed unchanged, with zero GL errors. Final
Custom with an empty vendor completed 30 seconds and exited with status 0.
Run `angle-metal-20261023-072023-db9066d1` reported
`MeoMeo Custom GPU 2026` and retained `Google (Google Inc. (Apple))` as vendor;
the same comparison passed. Both runs independently checked the loaded
backend path and ANGLE Metal host log. These are component observations, not
native IOSurface display or long-session product acceptance.

A separate Host025 QA fixture now has its own UUID and signed Device app.
`system-verify` accepted its full GPU0041 manifest. The first boot was correctly
rejected because copied userdata lacked a verified distribution binding.
No guest launched in that attempt. That guard is retained; the fixture must be
prepared through a valid binding-preserving clone or a fresh QA guest before
native display/input acceptance. The temporary F package/configuration swap
was restored before any F guest start; only the Host025 host executable update
remains in F. No canonical package was promoted.


The new Host025 fixture was then reset using only its newly copied QA guest
data; F's source userdata stayed intact. Normal prepare generated the new
instance's applied configuration and distribution binding without bypassing
the guard. Android reached Running with ADB UID 0 and the Play Store, Google
Play services and Root Manager packages present in the same boot. The guest
SurfaceFlinger and an in-guest GLES probe observed the requested Custom
renderer/vendor. The probe completed 120,000 ms of measured workload plus
1,000 ms warm-up (121,003 ms total), with zero GL errors and a passing
extension/limit/EGL comparison. Its requested 180,000 ms was normalized to the
probe's existing 120,000 ms bound; this is not a three-minute measurement.

Native presentation remains unaccepted: all collected samples have
`windowOcclusionVisible=false`, `received=0` and `presented=0`. Both AX Raise
and a title-bar coordinate attempt did not establish an unoccluded window.
The IOSurface producer implementation is present in the final DSO; its
`submit` path requires a client request. Initialization plus an occluded host
is insufficient evidence of either successful presentation or a producer
failure. A visible/unoccluded run with nonzero dimensions, receive/submit/
present counters and the first producer `published=1 gpu_copies=1` log is still
required. A user visibility request is pending. No display fallback or
visibility-policy bypass was introduced.


### Producer diagnostic and missing packaged bridge

The first static-scene one-shot snapshot timed out. After restarting only the
independent QA guest, two separate authenticated IOSurface snapshot requests
succeeded: first an application splash, then a frame from the active GLES
workload, both 1920 × 1080. The steady workload completed 120,000 ms plus
warm-up (121,011 ms total), with a passing comparison against the distinct
final default run. The comparator correctly rejected an initial comparison
against the same Custom model; that rejected invocation is retained as a
receipt and is not a runtime GPU failure. The successful separate-lease
snapshot establishes producer/IPC operation, not native Metal presentation,
zero-copy performance or control-editor acceptance.

At 00:44:30 UTC the first integrated QA session stopped following the engine's
`Idled to long, shutting down` message. The host config uses a 900-second
authenticated gRPC idle watchdog. This event is not recorded as an exit-status
11 crash. Inspection found no RuntimeBridge process: Host025 contained its
Python sources and bindings but omitted the interpreter and dependencies
required by the instance resource contract. Therefore the normal 30-second
status keepalive was absent. The build/install runtime completeness gate and
a complete replacement package are being prepared; increasing the watchdog
or bypassing visibility is not the fix.


Host026 now includes the recovered standalone Python 3.13.16 runtime with
grpc 1.76.0 and protobuf 6.33.6. The shared packaging validator probes that
exact interpreter, generated bindings and controller service, checks module
locations and internal symlinks, and is required by both build and install.
Incomplete diagnostic artifacts are explicitly marked non-installable. Four
focused packaging tests passed with the donor integration enabled. A real
negative installation of Host025 was rejected before staging or swap, with
the installed executable hash and inode unchanged.

Host026 built, passed packaged-runtime validation and strict deep codesign,
and was installed through the guarded script. Only the QA child's validated
manager-resource path changed; its UUID, nonce, bundle identity, authored icon
and guest data were retained. The subsequent normal boot launched the bundled
Python RuntimeBridge. Native metrics then recorded nonzero IOSurface receipt
at 1920 × 1080 and successful authenticated keepalives with zero keepalive
failures. The macOS window is still reported occluded and has zero presented
frames. A bounded twenty-minute lifecycle/keepalive observation is running;
its final result and visible control-editor acceptance remain pending.


### Completed bounded Host026 integration

The final six-run wrapper completed all six 120-second asynchronous GLES
windows without wrapper errors, keeping the same guest epoch and exact player
process identity. The runs recorded 172,179 draw submissions (239.1375 per
scheduled second in aggregate) and zero draw-completion samples. This is
submission throughput under an explicit 240 Hz request, not presented FPS,
game FPS, GPU-completion rate or physical scanout. The run also recorded 58
touch events; it was not an isolated no-interaction performance baseline.
All six capability captures reported zero GL errors, empty limit-query errors,
clean extension enumeration and the requested Custom renderer/vendor. The
complete 51-extension set, GL version, measured limits and EGL config matched
the saved default probe.

The lifecycle observer ran for 1,200.64 seconds and recorded forty live,
same-epoch samples, with forty keepalive successes and no keepalive/RPC or
transport-fallback failures. Its first 33 samples were occluded; the last seven
were visible, spanning 180.08 seconds between the first and last visible
samples. Visible samples recorded native submit/present activity with zero
Metal errors and zero CPU-copy/staging bytes. This is sampled visibility,
not a claim that the entire twenty minutes was continuously visible.

A separate persisted post-soak metric receipt recorded 62,693 received frames,
32,633 submissions and 31,849 presented frames, `actualUploadMode=iosurface`,
zero Metal errors, zero CPU pixel-copy bytes and zero staging bytes. Actual
macOS window captures show Android Home and the editable control overlay.
The marker was dragged directly on that Android canvas, nudged with Right,
and its changed normalized coordinates were read back in the inspector and
saved to the QA profile. Cross-window catalog drop, complete accessibility
acceptance, longer continuous visible play and primary rollout remain open.
Receipts are under local `qa/gpu-model-20261023/host026-final-analysis-*` and
`qa/control-editor-20261023/host026-live-native-editor-validation.json`.

The latest Azure guest export `6e35402b-9ced-4b3d-aa6f-2ac333677c1d` is now
locally retrieved and hash verified: 32 selected files, 3,969,502,605 payload
bytes, all 21 emulator-input hashes and five primary image hashes checked.
Its retrieval status is explicitly `downloaded_and_hash_verified_not_boot_verified`.
It has not been substituted into the above Host026 session; boot, root and
Store runtime validation of that new export remain separate work.
