# Managed MeoMeo Android system

`Scripts/package-meomeo-system.py` creates the fixed Android distribution that
the macOS app is allowed to start. It is the handoff boundary between the two
source builds:

```text
Linux AOSP meomeo_arm64 userdebug
  -> product provenance + locked repo manifest + composite emulator images

Apple Silicon Android Emulator host build
  -> engine receipt + source provenance + pinned manifest + extracted archive

platform-tools/adb + prebaked Google build-input hash
  -> one private .meomeo-system directory with system.json
```

The package has one immutable product identity: Android API 36, ARM64,
`meomeo_arm64`, `userdebug`, and the image package ID
`system-images;android-36;meomeo;arm64-v8a`. It is not an SDK image alias.
The loader checks this identity before a device can start.

## Inputs

The packager requires all of the following:

* an Android engine receipt from `Scripts/prepare-android-engine.py`. The
  receipt must point at a private source-built Darwin ARM64 host archive, and
  its source, pinned manifest, build provenance, ZIP and Mach-O engine hashes
  must agree;
* a Linux AOSP `meomeo_arm64` product output and the files emitted by
  `Scripts/build-android-guest.sh`:
  `meomeoplayer-provenance.txt`,
  `meomeoplayer-manifest.lock.xml`,
  `meomeoplayer-source.sha256`, and
  `meomeoplayer-artifacts.sha256`, plus the canonical
  `meomeoplayer-emulator-inputs.sha256` inventory;
* one complete `platform-tools` directory containing an executable `adb`;
* preferably the final Linux export at
  `emulator/arm64-v8a/` plus
  `meomeoplayer-emulator-inputs.sha256`, with `userdata.img` still present in
  the product root; or the legacy product QEMU composites, or a separately
  produced emulator-format root with a passed `emulator-format-provenance.json`.

The Linux provenance keeps the builder's original absolute paths in
`manifest_lock`, `source_hashes`, `artifact_hashes`, and `emulator_inputs`.
Those paths describe where the build ran and are not followed after the
export is copied to the Mac. When the downloaded inventories are in a
different local directory, pass each relocated file explicitly:

```bash
--guest-manifest /path/to/meomeoplayer-manifest.lock.xml \
--guest-source-hashes /path/to/meomeoplayer-source.sha256 \
--guest-artifact-hashes /path/to/meomeoplayer-artifacts.sha256 \
--guest-emulator-inputs /path/to/meomeoplayer-emulator-inputs.sha256
```

Each role requires its exact basename, and the manifest, source inventory,
artifact inventory, emulator inventory, image files, and boot support files are
validated from those local inputs before copy. A wrong role, missing file, or
hash mismatch fails packaging. The raw guest provenance is copied unchanged;
the managed guest wrapper adds `input_bindings` records containing the original
recorded path, the package-relative effective path, and the validated digest.
This is relocation metadata within the existing wrapper format, not a rewrite
of the Linux build facts.

Android 16 exports that apply the reviewed Quickstep hidden-navigation patch
may also include the `navigation` source-tree row, four typed Quickstep rows in
`meomeoplayer-source.sha256`, the eight matching path/hash fields in the raw
guest provenance, and `meomeoplayer-quickstep-hidden-navigation-patch.json`.
The packager validates the receipt schema, AOSP tag, Launcher3 source file,
the reviewed helper and patch digests, the exact Launcher3 revision/tag/blob
and before/after source hashes, and all inventory bindings before copying that
receipt to `provenance/guest/` and recording its package-relative binding in
the managed guest wrapper. The receipt must retain
`runtime_verified=false`; the package remains `BUILT_NOT_BOOT_VERIFIED`.
The wrapper's Quickstep source map carries the `navigation` source-tree hash
alongside the four typed producer rows. Older exports without these optional
rows remain supported; unknown roles, incomplete Quickstep field sets, and
mismatched hashes are rejected.

The compact-height SystemUI Compose patch follows the same optional export
contract. When present, `meomeoplayer-source.sha256` carries the four typed
`systemui-compact-qs-patch` rows and the raw guest provenance carries the
matching path/hash, status, source-revision, and `runtime_verified=false`
fields. The packager pins the reviewed helper and patch digests, the
`frameworks/base` revision, both reviewed source-file blob/before/after
records, the layout contract, and the producer role map before copying
`meomeoplayer-systemui-compact-qs-patch.json` into package provenance. Its
receipt remains source-application evidence; it does not establish booted or
rendered SystemUI behavior. Older exports without these SystemUI rows remain
valid.

The native Android 16 PermissionController grant action has the same optional,
receipt-bound contract. `Scripts/patch-guest-permission-dialog.py` applies one
exact, fail-closed change to
`packages/modules/Permission/PermissionController/res/values-v36/styles.xml`
at the pinned Permission module revision. `PermissionGrantButtonExpressive`
uses a content-sized height with a 48dp minimum, 8dp vertical padding,
centered label layout, the SettingsLib `LabelLarge` text appearance, and
sentence-case text. This keeps the native dialog, scroll container, IDs, and
secure-button behavior intact while allowing the grant label to remain
reachable at large density and font-scale combinations.

When present, the Linux build records the helper, checkout receipt, exported
receipt, and patched resource in `meomeoplayer-source.sha256` and binds their
digests through guest provenance and the artifact inventory. The packager
copies the exported receipt into package provenance only after all four roles,
the pinned base and patched resource hashes, and the receipt bytes agree.
Older exports without this optional PermissionController group remain valid.
The receipt records source-application evidence; it does not claim that a
booted permission dialog has been visually validated.

The export must carry the canonical emulator boot support inputs as well:
`VerifiedBootParams.textproto`, `advancedFeatures.ini`, `encryptionkey.img`,
`kernel_cmdline.txt`, `NOTICE.txt`, `system/build.prop`, and a `data/`
directory. The package places the build property at `build.prop` and copies
the other entries into the managed image root. Direct product exports bind
regular files and every `data/` member to `meomeoplayer-artifacts.sha256`;
canonical `emulator/arm64-v8a` exports bind every regular file to
`meomeoplayer-emulator-inputs.sha256`; legacy direct product exports bind
regular files and every `data/` member to `meomeoplayer-artifacts.sha256`;
prevalidated roots list the same hashes in `boot_inputs` in their format
provenance. A missing or changed support input makes packaging fail.

The normal Google-containing installable package requires
`--google-bundle`. This flag binds the package to the exact Google build input
used by the Linux guest build; it is not a sideload or a post-build injection
mechanism. The guest provenance must say
`google_bundle_status=PREBAKED_IN_GUEST` and contain the same SHA-256. A
Google-free installable export uses the separate `--aosp-only` contract
described below. A package without either input can only be made with the
explicit `--development-without-google` flag. That engineering export is
marked `NOT_PROVIDED` and is rejected by the normal app import path; it is not
a second user profile or a Store-capable fallback.

The guest provenance must also identify the source root route as
`meomeorootd` plus an app-facing `su` client. A legacy `adb root` statement
alone is rejected; the managed wrapper records the route and marks runtime
root validation as pending until the guest is actually exercised.

The raw AOSP `system.img` is not promoted into a complete emulator image.
There is no image concatenation, filesystem transplant, or guessed QEMU
header. If the Linux build does not emit the composite QEMU images, an image
export step must produce the prevalidated root described below.

An official Android SDK system-image directory is rejected when it is passed
as the guest product or emulator-format root. A canonical AOSP export normally
arrives with the standard ARM64 template metadata (`SystemImage.TagId=default`
and no `Pkg.Path`); after its ABI/API and product provenance pass, the
packager writes managed package metadata with
`Pkg.Path=system-images;android-36;meomeo;arm64-v8a` and
`SystemImage.TagId=meomeo`. The original input remains covered by the
emulator-input hash inventory. Legacy direct-product exports receive the same
managed metadata when the packager generates `source.properties`.

`--google-bundle` is treated as a build input only. The Linux guest provenance
must explicitly contain `google_bundle_status=PREBAKED_IN_GUEST` and a
matching `google_bundle_sha256`; otherwise packaging fails. The package
records the input name, tree hash and the fact that it was prebaked, but does
not copy the bundle into the runtime root or sideload it after the guest build.
The generated record sets `runtime_injected=false`,
`play_store_verified=false` and `play_integrity_verified=false`. This keeps a
Google bundle from being mistaken for a working Store integration.

## Composite image export contract

The preferred Linux product output contains this canonical export:

```text
emulator/arm64-v8a/
  kernel-ranchu
  ramdisk.img
  system.img
  vendor.img
  VerifiedBootParams.textproto
  advancedFeatures.ini
  encryptionkey.img
  kernel_cmdline.txt
  build.prop
  NOTICE.txt
  source.properties
  data/
meomeoplayer-emulator-inputs.sha256
userdata.img                       # product-root artifact inventory
```

Every regular file below `emulator/arm64-v8a` must have a matching path/hash
record in `meomeoplayer-emulator-inputs.sha256`. The final Linux builder may
emit duplicate identical `sha256sum` lines while constructing that report;
the packager accepts identical duplicates and rejects conflicting ones. The
root `userdata.img` is checked against `meomeoplayer-artifacts.sha256` and is
used as the package's userdata seed.

The canonical export's upstream `source.properties` is hashed as part of that
inventory and checked for ARM64/API 36 identity. The package copy is then
written with the managed MeoMeo `Pkg.Path` and `SystemImage.TagId` fields so
the runtime sees the same fixed product identity as `system.json`.

For the legacy direct product path, the following files must have matching
lines in `meomeoplayer-artifacts.sha256`:

```text
kernel-ranchu
ramdisk-qemu.img
system-qemu.img
vendor-qemu.img
userdata.img
```

The package stores either export under the standard managed-image names
`kernel-ranchu`, `ramdisk.img`, `system.img`, `vendor.img`, and `userdata.img`.
This is a role-preserving copy; the QEMU composite files are not rewritten.

If the product output cannot expose those names, the exporter must provide an
isolated root containing the five image files and a regular
`emulator-format-provenance.json`:

```json
{
  "schema": "meomeoplayer.emulator-format-provenance.v1",
  "status": "passed",
  "product": "MeoMeoPlayer",
  "origin": "aosp_meomeo_product",
  "guest_provenance_sha256": "<sha256 of meomeoplayer-provenance.txt>",
  "images": {
    "kernel": {"path": "kernel-ranchu", "sha256": "..."},
    "ramdisk": {"path": "ramdisk.img", "sha256": "..."},
    "system": {"path": "system.img", "sha256": "..."},
    "vendor": {"path": "vendor.img", "sha256": "..."},
    "userdata": {"path": "userdata.img", "sha256": "..."}
  },
  "boot_inputs": {
    "verified_boot_params": {"path": "VerifiedBootParams.textproto", "sha256": "..."},
    "advanced_features": {"path": "advancedFeatures.ini", "sha256": "..."},
    "encryption_key": {"path": "encryptionkey.img", "sha256": "..."},
    "kernel_cmdline": {"path": "kernel_cmdline.txt", "sha256": "..."},
    "build_properties": {"path": "build.prop", "sha256": "..."},
    "notice": {"path": "NOTICE.txt", "sha256": "..."},
    "data": {"path": "data", "sha256": "...", "entry_count": 1}
  }
}
```

The paths are relative to that root and every digest is checked before copy.
The prevalidated root is self-contained: its flattened `build.prop` and other
boot support files are never filled in from a separate `PRODUCT_OUT`, because
mixing support assets with its composite images would invalidate the export.
The provenance must refer to the exact guest provenance file supplied to the
packager. A root that identifies itself as an SDK image, contains an SDK
`system-images` package, or omits this record is rejected.

## Package layout

The resulting private directory has this shape:

```text
.meomeo-system-<release>/
  system.json
  emulator/                         # complete source-built host archive
  platform-tools/adb                # complete selected ADB tool directory
  system-images/android-36/meomeo/arm64-v8a/
    kernel-ranchu
    ramdisk.img
    system.img
    vendor.img
    userdata.img
    VerifiedBootParams.textproto
    advancedFeatures.ini
    encryptionkey.img
    kernel_cmdline.txt
    build.prop
    NOTICE.txt
    data/                           # exported userdata seed/support tree
    source.properties
  provenance/
    guest/{managed-guest-provenance.json,aosp-build-provenance.txt,
           aosp-manifest.lock.xml,aosp-source.sha256,aosp-artifacts.sha256,
           aosp-emulator-inputs.sha256,
           aosp-only-distribution-audit.json,
           meomeoplayer-quickstep-hidden-navigation-patch.json,
           meomeoplayer-systemui-compact-qs-patch.json}
    host/{managed-host-provenance.json,engine-receipt.json,
          engine-build-provenance.json,engine-source-provenance.json,
          engine-pinned-manifest.xml}
```

`system.json` inventories every regular file and relative internal symlink,
including size and SHA-256. Directories are implicit. The loader rejects
unlisted files, path traversal, external symlinks, changed hashes, a wrong
product identity, an SDK emulator, or an invalid `source.properties`.

The two provenance pointers in `system.json` point to the managed wrapper
records `managed-guest-provenance.json` and `managed-host-provenance.json`.
The wrappers carry the fixed product identity and the hashes needed by the
loader. The guest wrapper also carries `root_service=meomeorootd`,
`root_client=su`, `google_bundle_status`, `google_bundle_sha256`, and (for
the final Linux export) the copied emulator-input inventory path/hash. The
normal wrapper requires `PREBAKED_IN_GUEST` with a valid matching hash. The
engineering wrapper uses `NOT_PROVIDED` with a null Google hash and is not
installable by the normal app path. The original AOSP text provenance, host
source provenance, pinned manifests, emulator input hashes and engine receipt remain beside them as
raw evidence. Pointing the manifest at a raw build record would fail the
loader's schema check.

An explicit Google-free release uses `--aosp-only`. Its guest wrapper must
record `distribution_mode=AOSP_ONLY`,
`google_bundle_status=EXCLUDED_FROM_BUILD`, and a JSON `null` Google hash. It
must also bind
`provenance/guest/aosp-only-distribution-audit.json`, whose schema is
`meomeoplayer.aosp-only-distribution-audit.v1`. The audit is generated by the
clean Linux export and must report no Google APKs, no Google userdata, zero
userdata accounts, and a package-relative `guest_image_files` list covering
the boot, system, vendor, userdata, and seed payloads. The managed loader
matches every listed payload hash against the final package inventory before
loading it. This is an integrity and export-contract check; it does not grant
Google distribution rights or authenticate a builder's source server.

The output directory is created outside `Documents`, mode `0700`, with a
create-only output lock. Publication happens by renaming a fully built staging
tree. A failed invocation deletes only its own private staging tree; source
checkout, engine archive, ADB directory, and guest product output are never
modified.

## Example

Run this on the Mac after the Linux guest build and source-built host engine
are available:

```bash
Scripts/package-meomeo-system.py \
  --engine-receipt "$HOME/Library/Developer/MeoMeoPlayer/AndroidEngine/provenance/android-engine-receipt.json" \
  --guest-product-out /path/to/downloaded-product-output/emu64a \
  --platform-tools "$ANDROID_SDK_ROOT/platform-tools" \
  --google-bundle /path/to/the-same-google-bundle-directory \
  --release-id linux-aosp16-r4-1 \
  --output "$HOME/Library/Developer/MeoMeoPlayer/ManagedAndroid/MeoMeoAndroid.meomeosystem"
```

After the package passes verification and the managed guest smoke, open its
`.meomeosystem` directory with MeoMeoPlayer in Finder, or choose
**Settings → Runtime → Install MeoMeo Android…**. Both routes use the same
transactional installer. Installation is blocked while a device or lingering
runtime session is active. The installer retains any previous system package
and leaves device/userdata directories separate; opening a system package does
not start Android automatically.

Use `--emulator-format-root` only when the final `emulator/arm64-v8a` export
is not present and the direct QEMU composite files are also unavailable. A
normal Google-containing package command must also include
`--google-bundle /path/to/the/same-prebaked-build-input`. Use `--aosp-only` for
the installable Google-free release contract described above, and use
`--development-without-google` only for an explicit engineering export that
will be rejected as an ordinary MeoMeo Android install. The packager records
the Google hash as a build-input fact; it does not inject the bundle into the
guest and does not turn either contract into a Play Store or Play Integrity
verified device.

The packager does not claim that the root route has passed a runtime exercise,
that Play Store is functional, or that a game or Play Integrity accepts the
resulting guest. Those are runtime acceptance tests and service agreements,
not properties that can be manufactured by a manifest or by copying APKs.

## Opt-in managed guest integration

`ManagedAndroidGuestSmokeTests` loads only an explicitly supplied verified
managed package. It creates a fresh runtime and private ADB server and then
checks Android boot, an MMAP display frame at the production default resolution
(currently 1600 × 900), the visible root broker, actual UID 0 from `su`, and
Store/GMS/GSF package UIDs and paths in the same boot. It resolves and starts
the Store launcher through Android, requires a common Store PID across three
samples, rechecks enabled root and UID 0, then saves a fresh MMAP frame for
inspection. A Google sign-in redirect is allowed; it is not authentication
proof. Missing packages or a failed launch/root check fail the test. It does not
enter a Google account, download apps, request an integrity token, or automate
a game.

The optional RootProbe APK adds an ordinary app UID grant/revoke test. The
optional memory APK adds a fenced 32-byte ELF read from the project's own
probe process. A supplied probe is required to succeed; absent probes remain
`not_run`. These are separate from the official-debug-image host smoke.

```bash
MEOMEOPLAYER_MANAGED_SYSTEM=/absolute/path/MeoMeoAndroid.meomeosystem \
MEOMEOPLAYER_MANAGED_SMOKE_REPORT=/absolute/private/path/smoke.json \
MEOMEOPLAYER_ROOT_PROBE_APK=/absolute/path/MeoMeoRootProbe.apk \
MEOMEOPLAYER_MEMORY_PROBE_APK=/absolute/path/MeoMeoMemoryProbe.apk \
xcrun swift test --build-system native --jobs 2 \
  --scratch-path "$HOME/Library/Developer/MeoMeoPlayer/SwiftProductBuild" \
  --filter ManagedAndroidGuestSmokeTests
```

Without `MEOMEOPLAYER_MANAGED_SYSTEM`, the test skips before booting anything.
On 2026-10-16 the harness compiled successfully and this skip was verified;
that was a harness check before the managed guest build. The
[README](../README.md) records the later named b83 managed-guest smoke and its
limits. A different package still needs its own passed report. The local
finish coordinator requires a fresh passed report, both probe claims, the core
Google inventory, Store launch with root, and successful cleanup. If the fresh
guest fails, bounded host logs and private guest logcat are collected before
runtime cleanup; a diagnostic failure does not prevent cleanup. The coordinator
keeps sign-in, downloads, and Play Integrity explicitly unverified.
