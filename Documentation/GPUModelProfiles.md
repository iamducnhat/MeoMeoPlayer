# GPU model profiles

Status: host implementation built; strict native adapter link passed; selected-profile guest validation pending, 23 October 2026.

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
shared production helper passed. The source patch dry-run passed. The strict
GPU0041 adapter link also passed with the macOS 27 SDK, exact 27-symbol export
set, `dlsym` probe, code-sign verification, and no shared AEMU runtime or
dynamic lookup. Its receipt is
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0041-guest-gpu-model-20261023/build/backend-adapter-0041/receipt.json`.
This is a link and loading result, not a guest acceptance result: the new
candidate has not yet booted through the in-guest GL probe, and no selected
renderer/vendor has been observed from that candidate. The old GPU0039 engine
therefore remains the only runtime engine covered by the current acceptance
record; explicit-profile rollout stays blocked until the candidate and its
capability contract are validated. See [the native candidate record](../NativeRuntime/AndroidEngine/patches/new0041-guest-gpu-model.md).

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
download, or Play Integrity verdict was tested. Component-paired runs remain
pending.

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
