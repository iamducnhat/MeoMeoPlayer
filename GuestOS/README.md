# MeoMeoPlayer Android guest definition

This directory is the first concrete custom guest definition for MeoMeoPlayer.
It is an AOSP product overlay, not a wrapper around the Android Studio SDK
image and not a MuMuPlayer image. The overlay inherits the official Android 16
goldfish ARM64 product and changes only the product identity plus the native
MeoMeoPlayer home app.

The source is pinned by `Scripts/build-android-guest.sh` to the official AOSP
manifest tag `android-16.0.0_r4` (manifest commit
`15128c9e27cfa599c48d294babd39286ee8f1426`; the published annotated tag object
is `6a0aa432c646cef4c76b276c9a0f38ecaa6e0c59`). The script also verifies the
goldfish project commit from that manifest (`f3487b53aafe47000f08501243f5924526f1809a`). At that tag, the product chain is:

```text
meomeo_arm64.mk
  -> device/generic/goldfish/64bitonly/product/sdk_phone64_arm64.mk
     -> device/generic/goldfish/board/emu64a/details.mk
     -> device/generic/goldfish/product/phone.mk
```

The official board remains `emu64a`. That is deliberate: it keeps the
goldfish board, `kernel-ranchu`, fstab and emulator HAL inputs coupled to the
board definition that AOSP publishes. `PRODUCT_NAME`, brand, manufacturer and
model identify the MeoMeoPlayer product while the board keeps the official
goldfish wiring.

The build is one fixed `userdebug` product. It includes an in-guest root
broker and consent UI rather than relying on `adb root` alone:

```text
adb root
adb shell id
adb shell /system/bin/meomeo-rootctl status
adb shell /system/bin/meomeo-rootctl enable
adb shell /system/bin/meomeo-rootctl grant 10123
adb shell /system/bin/su -c 'id'
adb shell /system/bin/meomeo-rootctl revoke 10123
adb shell /system/bin/meomeo-rootctl disable
```

`meomeorootd` is launched by `init` as UID 0. `/system/bin/su` is a protocol
client, not a setuid binary: it sends a length-bounded request to the daemon,
which checks the peer UID and the live properties
`persist.meomeo.root.enabled` and `persist.meomeo.root.uids`. An approved
request is forked into its own worker and passes through
`/system/bin/meomeo-root-shell`, which uses AOSP's public `shell_exec`
entrypoint label for the product-owned helper; its userdebug SELinux
transition enters the visible AOSP `su` debug domain before invoking the
normal Android shell. The
upstream userdebug `su` policy is permissive and carries the debug access,
including ptrace and `/proc` access needed by a memory inspector; it is
deliberately visible in `ps`, `getcon` and audit logs. Each command has a
ten-minute limit and its process group is killed when the client disconnects or
the limit is reached.
`MeoMeoRoot` is a preinstalled platform-signed screen for the enable/disable
consent. `meomeo-rootctl status` returns JSON; the other control actions update
the same booted guest and never select a different image, profile or reboot
path. Root is visible to Android and is not hidden from Play services or an
app's own checks.

The product also builds a small host-capable `meomeoroot_protocol_test` for
the fixed frame format. The test covers the magic, version, size and mutation
guards; it does not claim a live Android boot until the pinned Linux build is
actually boot-tested.

`MeoMeoHome` is staged at build time from
`GuestTools/MeoMeoHome/`. The source directory is not edited or copied into
this repository by hand. The AOSP package under this overlay owns only the
Soong registration and product inclusion.

## Guest desktop and host navigation contract

`MeoMeoHome` is a compact, emulator-oriented HOME surface rather than a
replacement for the Android framework. It pins Play Store, Android Settings,
MeoMeo Root and Files, keeps launchable user apps in a responsive grid, and
hides bundled Calendar, Camera, Contacts, Gallery and DocumentsUI entries from
the initial grid. The `All apps` switch exposes the complete installed
launcher set; hidden packages remain installed and are never uninstalled.
Search and keyboard focus work against the same package-manager-backed list.

The macOS player owns Back, Home and Recent as actual host controls. The guest
therefore uses a product overlay at
`overlay/frameworks/base/core/res/res/values/config.xml` plus
`qemu.hw.mainkeys=1` to select Android's three-button interaction mode while
removing the duplicate software navigation surface and Android 12L taskbar.
`MeoMeoHome` also reapplies Android's documented sticky immersive flags when it
is the focused HOME activity. An edge swipe must not be the navigation
fallback: the guest's hidden software bar must not intercept the bottom edge
while the native host sends physical Back/Home/Recent events.

Managed startup verifies `config_navBarInteractionMode=0`,
`config_showNavigationBar=false`, and `qemu.hw.mainkeys=1`. If an existing
userdata image still resolves a non-zero mode, it first confirms the exact
AOSP package `com.android.internal.systemui.navbar.threebutton` in
`cmd overlay list`, then runs `cmd overlay enable-exclusive --category com.android.internal.systemui.navbar.threebutton`
for the affected user and
verifies the effective resource again. A missing package stops startup with an
actionable image error; it never guesses another overlay.

The decisions follow Android's primary documentation: [immersive mode](https://developer.android.com/develop/ui/views/layout/immersive),
[system bars](https://developer.android.com/design/ui/mobile/guides/foundations/system-bars),
and the [12L taskbar behavior](https://developer.android.com/about/versions/12/12L/summary).
The framework resource contract is pinned to AOSP's
[`config_showNavigationBar` and `config_navBarInteractionMode`](https://android.googlesource.com/platform/frameworks/base/+/android16-qpr1-release/core/res/res/values/config.xml),
the [AOSP three-button overlay manifest](https://android.googlesource.com/platform/frameworks/base/+/android-16.0.0_r4/packages/overlays/NavigationBarMode3ButtonOverlay/AndroidManifest.xml),
and the [`cmd overlay` implementation](https://android.googlesource.com/platform/frameworks/base/+/android-16.0.0_r4/services/core/java/com/android/server/om/OverlayManagerShellCommand.java).
The goldfish profile's `hw.mainKeys=no` default is overridden only for this
host-controlled product.

### Power menu policy

The product overlay sets `config_longPressOnPowerBehavior=1`, which is
AOSP's `LONG_PRESS_POWER_GLOBAL_ACTIONS` behavior. The guest does not provide
an assistant surface, so the AOSP default assistant value (`5`) would leave a
long Power press without a useful destination.

`config_longPressOnPowerForAssistantSettingAvailable=false` keeps Settings from
offering that unavailable assistant choice. AOSP still allows an existing
`Settings.Global.POWER_BUTTON_LONG_PRESS` value to override the resource default
in userdata; managed startup and QA must read the effective
`mLongPressOnPowerBehavior` before treating the power menu as available. The
overlay does not trigger shutdown or bypass the host's lifecycle ownership.

The host's ordinary Power key event and a long press are separate input paths.
A power-menu acceptance run must dispatch a bounded long press, verify the
native SystemUI Global Actions surface, and dismiss it without confirming a
power-off or reboot action.

## Build on Linux

The script stops before `repo init` on Darwin. It is designed for a Linux build
host with enough memory and disk for a complete AOSP checkout and output:

```bash
Scripts/build-android-guest.sh \
  --aosp-root /srv/meomeoplayer/aosp-android-16 \
  --gms-bundle /srv/meomeoplayer/gms-bundle \
  --jobs 4
```

The default preflight is a nominal 64 GiB RAM and 400 GiB free on the AOSP
filesystem. The RAM check allows a fixed 5% kernel/firmware reservation, so it
records both the exact `/proc/meminfo` value and the accepted measured floor.
Those nominal limits can be set explicitly for a known build machine with
`--min-ram-gib` and `--min-free-gib`; the chosen values and reservation are
recorded in the provenance file. A pre-existing checkout can be built without
a network sync:

```bash
Scripts/build-android-guest.sh \
  --aosp-root /srv/meomeoplayer/aosp-android-16 \
  --gms-bundle /srv/meomeoplayer/gms-bundle \
  --no-sync \
  --jobs 4
```

The script runs the current lunch form:

```bash
lunch meomeo_arm64 aosp_current userdebug
```

It then runs AOSP's aggregate `droid` target with bounded parallelism. That
target pulls the system, vendor, product, userdata, ramdisk, boot and
verified-boot outputs required by the product. The build also invokes the
pinned goldfish `emu_img_zip` rule. Its upstream product guard is extended by
one content-checked line from `sdk_% gcar_%` to
`sdk_% gcar_% meomeo_%`; the script records the HEAD file hash, patched file
hash and patch diff hash, and refuses any other dirty goldfish path. This
causes AOSP itself to stage the canonical ZIP and `emulator/arm64-v8a/` inputs:
`system.img`, `ramdisk.img`, `vendor.img`, `userdata.img`, `kernel-ranchu`,
`VerifiedBootParams.textproto`, `advancedFeatures.ini`, `encryptionkey.img`,
`kernel_cmdline.txt`, `build.prop`, `NOTICE.txt`, `source.properties` and
`data/`. It writes a locked repo manifest, source-overlay hashes, complete
emulator-input hashes, image hashes and a plain-text provenance record beside
the product output. A successful Linux build is recorded as
`BUILT_NOT_BOOT_VERIFIED`; booting the result is a separate verification step.

The repository intentionally does not include Google Play Store, Google Play
services, Google keys, credentials or an attestation bypass. A dual
root/Store image is built by passing an operator-provided external bundle:

```bash
MEOMEOPLAYER_GMS_BUNDLE=/srv/meomeoplayer/gms-bundle \
Scripts/build-android-guest.sh \
  --aosp-root /srv/meomeoplayer/aosp-android-16 \
  --gms-bundle /srv/meomeoplayer/gms-bundle \
  --jobs 4
```

`bundle.json` must declare exactly three signed roles: `com.android.vending`,
`com.google.android.gms` and `com.google.android.gsf`, with SHA-256 APK hashes,
current signer hashes, `signing_lineage_verified: true`, and a privileged
permission list. `Scripts/validate-meomeo-gms-bundle.py` checks the APKs,
requires v3 verification and, when the AOSP apksig tools are available,
checks the GMS/GSF shared-UID signing lineages before generating the three
Soong imports and partition-specific privileged-permission allowlists. The
Store APK may legitimately have no proof-of-rotation lineage; the helper
still verifies its active v3 signer and package identity. The bundle is never
copied into this repository. A root-only engineering image is allowed only with
the explicit `--development-without-google` flag; a normal invocation fails
closed when the bundle is missing. A release/Store export must always provide
the bundle.

For an explicit engineering-only build without Google packages:

```bash
Scripts/build-android-guest.sh \
  --aosp-root /srv/meomeoplayer/aosp-android-16 \
  --development-without-google \
  --jobs 4
```

Installing a compatible signed bundle beside `meomeorootd` means Play Store
and the root broker are present in the same Android guest. It does not promise
Google account login, Play certification, Play Integrity acceptance or game
server acceptance; those remain runtime tests of the exact external package
set and visible root state. The Linux build provenance records
`google_bundle_status=PREBAKED_IN_GUEST` and the canonical tree hash consumed by
the managed-system packager. A build without the bundle records
`google_bundle_status=NOT_PROVIDED` and `play_store=not included`, so a normal
Store package cannot accidentally reuse an engineering-only guest.

## Manual self-hosted CI

`.github/workflows/build-android-guest.yml` is intentionally
`workflow_dispatch` only. It requires a self-hosted Linux x64 runner carrying
the labels `self-hosted`, `Linux`, `X64` and `custommeomeoplayer-aosp`; it does
not schedule a paid hosted runner. The repository variable
`MEOMEOPLAYER_AOSP_ROOT` can point to a persistent checkout outside the
workspace. If it is absent, the workflow uses
`${GITHUB_WORKSPACE}/.aosp-android-16` as a safe disposable default. A runner
environment variable named `ANDROID_GUEST_AOSP_ROOT` is accepted as a second
fallback. No global `HOME` or SDK directory is rewritten.

The manual `jobs` input is limited to 1, 2, 3, 4, 6, 8, 12 or 16; the build
script caps the selected value to the runner's online CPU count. The
`upload_images` input defaults to false. Every run retains a small, run-scoped
evidence artifact containing the build context and console log. Only a
successful build adds the provenance file, locked manifest, source hash and
image hash; a failed build cannot contribute stale product-output files from a
previous run. The full AOSP checkout and its `.repo` metadata are never
uploaded. Image files are staged and uploaded only when `upload_images` is
explicitly enabled, because that artifact can be many gigabytes.

The current build script hashes exactly these product-output names when they
exist: `boot.img`, `ramdisk.img`, `system.img`, `vendor.img`, `product.img`,
`userdata.img`, `super.img`, `vbmeta.img`, `kernel-ranchu`,
`ramdisk-qemu.img`, `system-qemu.img`, `vendor-qemu.img` and
`sdk-repo-linux-system-images.zip`. It also writes
`meomeoplayer-emulator-inputs.sha256` for every regular file under the
canonical `emulator/` staging tree. The workflow's opt-in image artifact keeps
both this ZIP and the staging tree alongside the explicit image list.

The Android Emulator's documented system directory requires
`kernel-ranchu`, `ramdisk.img`, `system.img` and `userdata.img`; the first three
are selected as kernel, boot partition and read-only system image, while
`userdata.img` seeds the writable `userdata-qemu.img` for an AVD. The current
hash inventory therefore covers the documented core filenames, plus any
goldfish QEMU variants emitted by the build. A hash entry proves only that the
build emitted and hashed that file. It does not prove that a raw AOSP
`system.img` is already a complete SDK system-image package or that the output
imports successfully into an AVD; packaging, metadata, boot and runtime import
still require a pinned Linux build and a separate emulator boot test.

See the [Android Emulator system-directory documentation](https://developer.android.com/studio/run/emulator-commandline), the [pinned Android 16 goldfish tag](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4), and the [pinned goldfish revision used by the build script](https://android.googlesource.com/device/generic/goldfish/+/f3487b53aafe47000f08501243f5924526f1809a) for the distinction between standard AVD input names and optional QEMU packaging variants. The pinned `android-16.0.0_r4` tree does not expose the newer `tasks/emu_img_zip.mk` path, so this project makes no claim about those optional files until the pinned Linux build emits them.

## Official source references

- [AOSP manifest `android-16.0.0_r4`](https://android.googlesource.com/platform/manifest/+/refs/tags/android-16.0.0_r4)
- [Goldfish tree at `android-16.0.0_r4`](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4)
- [Official ARM64 goldfish product](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4/64bitonly/product/sdk_phone64_arm64.mk)
- [AOSP build/lunch documentation](https://source.android.com/docs/setup/build/building)
- [AOSP init language and service definitions](https://android.googlesource.com/platform/system/core/+/refs/tags/android-16.0.0_r4/init/README.md)
- [AOSP system properties](https://source.android.com/docs/core/architecture/configuration/add-system-properties)
- [AOSP SELinux customization](https://source.android.com/docs/security/features/selinux/customize)
- [AOSP userdebug `su` public policy](https://android.googlesource.com/platform/system/sepolicy/+/android16-release/public/su.te)
- [AOSP userdebug `su` private policy](https://android.googlesource.com/platform/system/sepolicy/+/android16-release/private/su.te)
