# Player-managed Android distribution reference

Date: 2026-10-15 (Asia/Ho_Chi_Minh)

This note answers the implementation question raised by the project: how MuMuPlayer Pro and BlueStacks Air can present a usable Android environment on Apple Silicon, and what MeoMeoPlayer must change to support one guest with both Play Store and root.

The investigation used two evidence classes:

- Read-only inspection of the installed `/Applications/MuMuPlayer Pro.app`, `/Applications/BlueStacks.app`, and the saved MuMu guest reports in `research/mumu-inspection/`.
- Current vendor documentation from MuMuPlayer and BlueStacks, plus the existing Android/AOSP and Google documentation already recorded in `research/mumu-apple-silicon-research.json`.

No competitor emulator was launched. No competitor disk was mounted, modified, extracted, copied into this project, or used as a MeoMeoPlayer runtime. Strings and package metadata are evidence of shipped interfaces or image contents; they are not a substitute for a live service response.

## Direct finding

MuMu's product shape is an independently packaged Android virtual device, not an Android Studio window with a few settings around it. The installed bundle contains an ARM64 QEMU system emulator, an ARM64 Linux kernel, an initrd, QCOW2 guest disks, a Metal-based renderer, bundled ADB, and a macOS host application carrying the Hypervisor entitlement. BlueStacks Air has the same broad shape in the installed artifact: an ARM64 `qemu-system-aarch64`, a Hypervisor-linked host, HVF kernel/initrd files, QCOW2 root/data disks, and a Vulkan/MoltenVK graphics stack.

The required combined behavior is therefore technically an image and runtime design decision:

```text
one MeoMeo Android image
  ├─ Google package set and Play Store preloaded at image-build time
  ├─ userdebug/eng root path (adbd root and a controlled app-facing su path)
  ├─ explicit privileged memory service for process maps/read/dump/scan
  ├─ coherent device profile (model, fingerprint, IMEI, serial, Android ID)
  └─ QEMU + HVF + guest kernel/initrd + per-instance writable data disk
```

Root and Play Store must be properties of the same guest image and boot profile. They should not be implemented as an SDK image selector, a post-boot APK transplant, or two mutually exclusive runtime modes. The current MeoMeoPlayer guest definition has root-oriented AOSP build intent, but it still deliberately omits the Google package set and has not yet produced a boot-verified image. Consequently, the combined Play Store-plus-root feature is not implemented in MeoMeoPlayer today.

## Evidence from MuMuPlayer Pro

The vendor documentation confirms the product behavior at the feature level:

| Evidence | What it establishes | Boundary |
| --- | --- | --- |
| [Play Android games on Mac with MuMuPlayer](https://www.mumuplayer.com/help/mac/play-android-games-on-macbook-with-mumuplayer-pro.html) | MuMu says Play Store is already downloaded in the Mac emulator and instructs the user to search and install a game from it. | Vendor workflow documentation; it does not itself prove a current account, Play Protect certification, or Play Integrity verdict. |
| [MuMu root/Magisk guide](https://www.mumuplayer.com/blog/how-to-use-magisk-on-mac.html) | MuMu explicitly exposes `System Disk Mode: Writable`, `Root Access`, a bundled `su` path, and a restart workflow for installing a root manager. | This confirms a product-supported guest root path. It does not prove that every app receives root or that Google accepts the guest as a physical device. |
| [MuMu developer support](https://www.mumuplayer.com/help/mac/developer-support-function.html) | MuMu exposes a CLI/ADB control plane and fields for device model, brand, MIIT/model identifier, IMEI, resolution/DPI, CPU/RAM, GPU, ADB port, and `vmRootEnable`. | Documented controls are configuration surfaces, not certification credentials. |
| [MuMu multi-instance settings](https://www.mumuplayer.com/help/mac/multi-instance.html) | MuMu supports per-device model, IMEI/phone number, display, GPU, CPU/RAM, writable/read-only system disk, dynamic FPS, storage and cloning. | The guide does not reveal the proprietary implementation or prove live performance. |

The strongest saved runtime evidence is `research/mumu-inspection/guest-readonly-state.json`. Its selected guest report records both:

- `uid=0(root) ... context=u:r:su:s0` for the shell;
- `package:/system/priv-app/Phonesky/base.apk=com.android.vending` plus Phonesky split APKs;
- Google Play Services/GSF/Play Games package entries.

Those two observations are in one guest-state report, so they establish that MuMu's current inspected image can contain the Play Store package and expose a root shell together. They do not establish that a Google account was signed in during that exact capture or that a game passed a server-side integrity decision while root was enabled. The user's direct observation that MuMu reaches the Liên Quân login flow is consistent with the product evidence, but the saved reports do not turn it into a Play Integrity proof.

The saved static inspection at `research/mumu-inspection/runtime-static.json` adds the host-runtime structure:

- `/Applications/MuMuPlayer Pro.app/Contents/MacOS/MuMu Android Device.app/Contents/MacOS/qemu/libqemu-aarch64-softmmu.dylib` is an ARM64 QEMU library with an embedded QEMU 8.0.4 banner.
- The same host app links Hypervisor.framework and contains HVF symbols such as `hv_vm_create`, `hv_vm_map`, `hv_vcpu_run` and `hv_vcpus_exit`.
- `system.qcow2` is a QCOW2 v3 guest system disk; `Image` is an ARM64 Linux kernel; `initrd.img` is a gzip initrd.
- `libRenderer.dylib` links Metal, IOSurface, CoreVideo and related macOS graphics/audio frameworks.
- The outer app carries `com.apple.security.hypervisor=true` and uses an application group for its runtime components.

The same inspection found MuMu's shipped per-package property configuration. It includes rules for `com.android.vending` and `com.google.android.*`, and the image has a catalogue of phone profiles. This explains how a player can expose a coherent model/profile surface, but property files are not Google certification, hardware-backed KeyMint, or a Play Integrity credential.

## Evidence from BlueStacks Air

BlueStacks' current official documentation confirms a similar product-facing decomposition:

- [BlueStacks Air settings](https://support.bluestacks.com/hc/en-us/articles/32272893259533-How-to-use-the-Settings-Menu-on-BlueStacks-Air) documents performance CPU/RAM controls, display resolution/DPI, graphics renderer and FPS options.
- [BlueStacks Air multi-instance manager](https://support.bluestacks.com/hc/en-us/articles/34711762593037-How-to-create-and-manage-instances-using-the-Multi-instance-Manager-on-BlueStacks-Air) documents fresh/clone instances, per-instance CPU/RAM/resolution/performance/DPI, rename, reorder and batch operations.
- [BlueStacks Air gamepad support](https://support.bluestacks.com/hc/en-us/articles/32442639283725-Gamepads-on-BlueStacks-Air) documents the BlueStacks Store flow ending in `Install from Google Play`.
- [BlueStacks Play Store sign-in](https://support.bluestacks.com/hc/en-us/articles/360059697231-How-to-log-in-to-Google-Play-Store-on-BlueStacks-5) documents the Google account and Play Store flow for BlueStacks' App Player family. The page is labelled BlueStacks 5, so it should not be treated as a Mac Air-specific runtime proof by itself.

Read-only inspection of the installed BlueStacks Air files found:

| File | Observation | Meaning |
| --- | --- | --- |
| `BlueStacks.app/Contents/MacOS/qemu-system-aarch64` | ARM64 Mach-O; links `/System/Library/Frameworks/Hypervisor.framework`, `ParavirtualizedGraphics.framework`, `Metal.framework`, `vmnet.framework` and CoreAudio. | A bundled host VM path with Apple acceleration and native graphics/audio integration. |
| `BlueStacks.app/Contents/img/kernel_hvf` | ARM64 Linux kernel image. | Guest boot input is bundled with the app. |
| `BlueStacks.app/Contents/img/initrd_hvf.img` | gzip initrd. | Guest early userspace is bundled with the app. |
| `BlueStacks.app/Contents/img/Root.qcow2` | QCOW2 v3, 10 GiB virtual size. | Read-only/base guest system disk shape. |
| `BlueStacks.app/Contents/img/data-org.qcow2` | QCOW2 v3, 128 GiB virtual size. | Separate writable/data image shape. |
| `BlueStacks.app/Contents/Frameworks/lib64/vulkan/libMoltenVK.dylib` | Bundled MoltenVK plus `libOpenglRender.dylib`. | A packaged graphics translation path rather than a bare display bridge. |
| `BlueStacks.app/Contents/MacOS/BlueStacks` | ARM64 host executable strings include `setEnableRootAccess`, `getRootAccessEnabled`, `Enable root access`, `Root Access`, `Failed to enable root access`, `setDeviceProfile`, `deviceManufacturer`, `deviceBrand`, `deviceModel`, `Install from Google Play`, and `enableAdbAccess`. | Strong static evidence that root, device profiles, ADB and Google Play installation are product control surfaces in this build. It does not prove their current runtime state. |

The local BlueStacks inspection does not establish the exact guest package signatures, Play Protect state, or whether the Air build's root toggle is equivalent to MuMu's app-facing `su`. Those questions require a permitted runtime observation or vendor documentation; the product architecture does not depend on guessing them.

## What must change in MeoMeoPlayer

### 1. Make the Android distribution the primary product

Remove the current user-facing concept of choosing among SDK/API backends. Keep backend selection as an internal development migration field only, and ship one primary MeoMeo runtime made of:

- a pinned ARM64 QEMU/HVF host;
- a pinned guest kernel and initrd;
- a MeoMeo Android product image;
- a signed/verified base system disk plus a per-instance writable data disk;
- a native display/input/audio/camera bridge;
- a device/profile manager and memory service.

This is the boundary demonstrated by both installed products. The macOS UI is a manager and controller; Android itself is the product payload.

### 2. Put Play Store into the image at build time

The rootable SDK image currently audited by MeoMeoPlayer contains a `LicenseChecker` stub rather than the full Phonesky package. A normal user-space install of the separately extracted Phonesky APK is not a valid fix: the saved audit shows a different signer and no v3 proof-of-rotation relationship, and the full package requires privileged placement and Google package coordination.

For the real MeoMeo image, the Google package set must be selected before image creation and installed as a coherent privileged set, including the package-manager allowlists, shared-UID relationships, permissions, filesystem metadata and any vendor-approved distribution terms. A runtime APK transplant should be rejected by the build pipeline. The image should expose `com.android.vending`, GMS, GSF and the required setup/permission providers from first boot.

Whether MeoMeo can legally redistribute a full Google package set is a separate licensing decision. The engineering design can support a preloaded licensed image or a user-provided licensed image; it cannot manufacture Google's signing keys or certification records.

### 3. Make root a boot profile, not a competing image

The single guest must support a `rootMode` profile that is selected before boot and persisted with the instance:

- `adbd` runs as root in the development image;
- an explicit app-facing `su`/root manager is included if applications need it;
- the service policy/SELinux domain and allowed capabilities are defined in the image;
- system/data disks can be writable when root tooling needs system changes;
- the normal non-root profile remains available for compatibility experiments without replacing the device or its Google package set.

The Play Store and root paths must share the same guest data and package database. Enabling root must not replace `com.android.vending`, clear Google account state or boot a different Android image. A test is only passing if one cold-booted instance can show both `id` as root and the Phonesky package while the Play Store process is running.

### 4. Put memory reading behind an explicit guest service

Root shell access is not the same as application memory access. The MeoMeo image needs a dedicated privileged memory agent with:

- process/module enumeration;
- `/proc/<pid>/maps` capture;
- bounded reads from selected readable ranges;
- region dump, byte/value search and watch/re-scan;
- an authenticated per-instance transport to the macOS UI.

The memory agent can use root capabilities inside the controlled guest. It should be versioned with the image and tested while Play Store and the target game are running. The host-side VMM can add physical-memory snapshots later, but that is a separate capability from process virtual-memory reads.

### 5. Treat device profile as a coherent bundle

The model selector should generate one profile record rather than independently changing a few strings. At minimum the record should contain brand, manufacturer, product/device/model, build fingerprint/type/tags, Android release/API, serial, IMEI/MEID, Android ID, telephony/network values, GPU family, resolution/DPI, ABI and camera/sensor declarations. The guest applies it before framework services and Google packages start.

Changing identity after account setup should require a new instance or an explicit reset because Google and game services can bind state to the previous identity. The profile is for compatibility and reproducibility; it is not a certified hardware identity.

### 6. Copy the useful UX surface

The first focused settings group should follow the common subset demonstrated by both players:

| Group | MeoMeoPlayer controls |
| --- | --- |
| Device | preset/custom model, brand, model code, IMEI, phone number, Android ID/serial policy, root mode |
| Display | width/height, DPI, portrait/landscape, rotation, FPS overlay, frame cap |
| Performance | CPU cores, RAM, performance mode, background FPS, GPU renderer/profile |
| Data | base image, writable system flag, per-instance data path, clone/export/restore, disk cleanup |
| Developer | ADB port, root shell, memory service, touch/key injection, logs, shared folder, proxy CA for development |
| Input | keyboard/mouse/gamepad mapping, multi-touch, trackpad gestures, per-game profiles |

The UX should describe root, writable system and memory tools as development controls. It should not present them as “certification” or promise that a third-party game will accept them.

## Integrity and Liên Quân boundary

The inspected MuMu image contains Google packages, KeyMint/remote-provisioning names and release-key-style device profiles, but no saved evidence of a device-specific hardware attestation key, a Google-issued certificate chain, or a successful Play Integrity response. Those are external trust decisions. A profile catalogue, IMEI, release-key text or a CA certificate cannot be substituted for them.

The saved Liên Quân inspection found the installed game's `com.gamesafe.ano.AnoSdk`, `libanogs.so` and `libanort.so`, and the public Garena notices in the project record that emulator play is unsupported or restricted. This supports a layered game/client/server risk check, but it does not identify the exact source of the user's `access temporary restricted` message. MeoMeoPlayer can build a high-fidelity rooted guest and run a repeatable compatibility test; it must not label that as a guaranteed Play Integrity or Garena acceptance result.

## Evidence ledger

| Claim | Evidence type | Confidence |
| --- | --- | --- |
| MuMu is a bundled Android VM product on Apple Silicon | Installed static artifact: QEMU, kernel, initrd, QCOW2, HVF linkage/entitlement, Metal renderer | High |
| MuMu documents Play Store preinstalled on Mac | Vendor documentation | High for documented workflow |
| MuMu documents root and a bundled `su` path on Mac | Vendor root guide plus host/image strings | High for product root path |
| One inspected MuMu guest has root shell and Phonesky path | Saved guest runtime report | High for that capture; not a Play Integrity result |
| BlueStacks Air bundles its own ARM64 VM/graphics path | Installed static artifact | High |
| BlueStacks Air exposes root and device profile controls | Root/profile strings in shipped host binary | Medium-high for control surface; runtime activation unknown |
| BlueStacks Air provides Google Play installation flow | Vendor Air support page | High for documented install flow |
| MuMu/BlueStacks have accepted Play Integrity or hardware attestation | No qualifying evidence found | Unknown; do not claim |
| MeoMeoPlayer currently has one guest with functional Store plus root | Current project state | No; not implemented/boot-verified |

The implementation decision from this research is therefore explicit: the next Android milestone must be a single source-built MeoMeo image with the Google package set and root path designed together. The SDK/API chooser and the current `LicenseChecker`-stub route cannot be the product architecture for the user's requirement.

## Pinned Android 16 image/export target audit

The pinned goldfish tag does contain the emulator image packaging rules, but the path is easy to miss. The file is [`build/tasks.workaround/emu_img_zip.mk`](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4/build/tasks.workaround/emu_img_zip.mk), not `build/tasks/emu_img_zip.mk`. The pinned [`build/make/core/main.mk`](https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/core/main.mk) includes it explicitly after the module makefiles:

```make
-include device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk
```

For `sdk_phone64_arm64`, this file is active because the product name matches `sdk_%`. The exact Linux build sequence is therefore:

```bash
source build/envsetup.sh
lunch sdk_phone64_arm64-eng
m -j"$(nproc)" emu_img_zip
```

`goog_emu_imgs` is a compatibility alias for the same package target:

```bash
m -j"$(nproc)" goog_emu_imgs
```

The output target is declared as `$(PRODUCT_OUT)/sdk-repo-linux-system-images.zip`. With this product's `PRODUCT_DEVICE := emu64a` in [`64bitonly/product/sdk_phone64_arm64.mk`](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4/64bitonly/product/sdk_phone64_arm64.mk), the concrete path is:

```text
out/target/product/emu64a/sdk-repo-linux-system-images.zip
```

The staging directory before zipping is:

```text
out/target/product/emu64a/emulator/arm64-v8a/
```

The individual build outputs are kept directly under `out/target/product/emu64a/`:

```text
system-qemu.img
ramdisk-qemu.img
vendor-qemu.img
kernel-ranchu
userdata.img
```

The pinned makefile copies the generated composite files into the SDK-compatible names under that ABI directory:

| Build output | Archive name | Evidence / consequence |
| --- | --- | --- |
| `system-qemu.img` | `arm64-v8a/system.img` | `core/Makefile` constructs `system-qemu.img` with `mk_combined_img` from `vbmeta.img` and `super.img`; the packaging rule renames that composite file to `system.img`. It is not the plain raw `system.img`. |
| `ramdisk-qemu.img` | `arm64-v8a/ramdisk.img` | `core/Makefile` concatenates the normal ramdisk and internal vendor ramdisk into the QEMU ramdisk; the packaging rule renames it. |
| `vendor-qemu.img` | `arm64-v8a/vendor.img` | `mk_qemu_image.sh` wraps the vendor filesystem image in the QEMU-compatible partition layout; the packaging rule renames it. |
| `kernel-ranchu` | `arm64-v8a/kernel-ranchu` | [`board/emu64a/details.mk`](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4/board/emu64a/details.mk) copies `$(EMULATOR_KERNEL_FILE)` to this product output name; [`board/kernel/arm64.mk`](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4/board/kernel/arm64.mk) selects the ARM64 QEMU kernel artifact. |
| `userdata.img` (and generated `data/`) | `arm64-v8a/data/` | The package target depends on `userdata.img`, whose build also creates `PRODUCT_OUT/data`; the zip rule copies the `data/` directory. The pinned rule does not copy `userdata.img` itself into the zip. |

The other package files copied beside those images are `NOTICE.txt`, generated `source.properties`, the basename `build.prop` copied from `system/build.prop`, `VerifiedBootParams.textproto`, `advancedFeatures.ini`, `kernel_cmdline.txt` and `encryptionkey.img` when present. This is the SDK system-image package layout that a standard emulator image installer expects: the image filenames in the archive are compatibility names, while the files are built from the QEMU-specific composites.

There are two different build questions here:

1. `m droid` is sufficient to build the composite image prerequisites. The pinned [`build/make/core/Makefile`](https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/core/Makefile) adds `system-qemu.img`, `vendor-qemu.img`, the concatenated `ramdisk-qemu.img`, and `VerifiedBootParams.textproto` to `droidcore-unbundled` when `BUILD_QEMU_IMAGES := true`; the goldfish [`BoardConfigCommon.mk`](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4/board/BoardConfigCommon.mk) sets that flag. `droid` defaults to `droid_targets`, which depends on `droidcore-unbundled` in the pinned [`main.mk`](https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/core/main.mk). Thus `m droid` can leave the individual files in `out/target/product/emu64a/`.
2. `m droid` does **not** request the SDK image zip itself. The actual archive target is `emu_img_zip` (or its alias `goog_emu_imgs`), whose dependency list explicitly includes all composites, `userdata.img`, `kernel-ranchu`, `ACP` and `soong_zip`. The packager must request this target or check for the exact `sdk-repo-linux-system-images.zip` path after a build.

The generic `sdk`/`sdk_repo` targets in pinned `build/make/core/Makefile` and `development/build/tools/sdk_repo.mk` package the monolithic SDK and repository metadata. They are not the direct target for this goldfish system-image ZIP. The goldfish workaround target is the authoritative route for this product. Consequently, the previous project assertion that the pinned tag had no emulator ZIP rule needs this correction: it has no file at the newer `build/tasks/emu_img_zip.mk` path, but it does have the active workaround file at `build/tasks.workaround/emu_img_zip.mk`.

### MeoMeo product-name caveat

The exact upstream target above is active for `sdk_phone64_arm64`, but the current project overlay lunches `meomeo_arm64` and sets `PRODUCT_NAME := meomeo_arm64`. The pinned workaround is guarded by:

```make
ifneq ($(filter sdk_% gcar_%, $(TARGET_PRODUCT)),)
```

That guard tests `TARGET_PRODUCT`, which comes from the lunch product name; it does not test `PRODUCT_DEVICE` (`emu64a`) and it does not test the inherited product's origin. Therefore the current `lunch meomeo_arm64 ...` build still gets the composite prerequisites through `m droid`, but the upstream `emu_img_zip` rule is not active for that product and `m emu_img_zip` must not be assumed to create a ZIP. A product-specific build must explicitly activate an adapted, provenance-recorded copy of this official packaging rule (or widen the guarded product set in the pinned checkout) before using the target for MeoMeo. Changing the product back to `sdk_phone64_arm64` would lose the MeoMeo product configuration and is not a valid workaround.

This distinction explains the current project state precisely: `Scripts/build-android-guest.sh` invokes `m droid`, so it can emit `system-qemu.img`, `ramdisk-qemu.img`, `vendor-qemu.img`, `kernel-ranchu` and `userdata.img` under the MeoMeo `PRODUCT_OUT`; it does not currently emit `sdk-repo-linux-system-images.zip`. The packager may consume those direct composites after a successful build, or the next guest-build change may add a MeoMeo-scoped export target based on the pinned official rule.

## Pinned emulator ZIP member and boot-input audit

The pinned [`emu_img_zip.mk`](https://android.googlesource.com/device/generic/goldfish/+/refs/tags/android-16.0.0_r4/build/tasks.workaround/emu_img_zip.mk) has one authoritative dependency list. For `sdk_phone64_arm64`, every item in `INTERNAL_EMULATOR_PACKAGE_FILES` is a hard dependency; the three QEMU images and the data directory are also hard dependencies:

| Class | Product output / input | ZIP result | Status in the pinned target |
| --- | --- | --- | --- |
| System composite | `system-qemu.img` | `arm64-v8a/system.img` | **Required.** Created by [`core/Makefile`](https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/core/Makefile) with `mk_combined_img` from `vbmeta.img` and `super.img`. |
| Vendor composite | `vendor-qemu.img` | `arm64-v8a/vendor.img` | **Required.** The target depends on it and copies it explicitly. A managed packager that claims to reproduce the official ZIP must retain/hash this file; omitting it is an incomplete export. |
| QEMU ramdisk composite | `ramdisk-qemu.img` | `arm64-v8a/ramdisk.img` | **Required.** The build concatenates the normal ramdisk and internal vendor ramdisk. |
| Kernel | `kernel-ranchu` for ARM64 | `arm64-v8a/kernel-ranchu` | **Required.** `emu64a/details.mk` copies the selected `EMULATOR_KERNEL_FILE` to this name. |
| Kernel command line | `kernel_cmdline.txt` | `arm64-v8a/kernel_cmdline.txt` | **Required.** `board/kernel/arm64.mk` copies `arm64_cmdline.txt` to this product output name. |
| Userdata build | `userdata.img` and generated `data/` | `arm64-v8a/data/` | **`userdata.img` is a hard dependency, but the ZIP copies `data/`, not `userdata.img`.** A managed package that needs a seed image should preserve the direct `userdata.img` separately. |
| Verified boot metadata | `VerifiedBootParams.textproto` | `arm64-v8a/VerifiedBootParams.textproto` | **Required by the ZIP target.** It is generated by the QEMU block in `core/Makefile` from `vbmeta.img` and `system.img`; it is not an optional best-effort file in `emu_img_zip.mk`. |
| Emulator feature config | `advancedFeatures.ini` | `arm64-v8a/advancedFeatures.ini` | **Required by the ZIP target.** `product/phone.mk` copies the goldfish `data/etc/advancedFeatures.ini` into `PRODUCT_OUT`. |
| Emulator encryption seed | `encryptionkey.img` | `arm64-v8a/encryptionkey.img` | **Required by the ZIP target.** `product/generic.mk` copies `data/etc/encryptionkey.img` into `PRODUCT_OUT`. |
| Image source metadata | generated `source.properties` | `arm64-v8a/source.properties` | **Required by the ZIP target.** It is generated from `PRODUCT_SDK_ADDON_SYS_IMG_SOURCE_PROP`. |
| Build property | `system/build.prop` | `arm64-v8a/build.prop` | **Required by the ZIP target.** The copy uses `$(notdir ...)`, so the archive name is `build.prop`, not `system/build.prop`. |
| Notice | generated `NOTICE.txt` | `arm64-v8a/NOTICE.txt` | **Required by the ZIP target.** |
| ZIP tool | `ACP`, `SOONG_ZIP` | no archive member | **Required build tools.** |

The target also has conditional additions that do not apply to `sdk_phone64_arm64`/`emu64a`: `dex2oat` and `dex2oatd` for `sdk_goog3_*`, and the automotive metadata JSON for `emulator_car64_*`. They should not be added to the ARM64 phone export unless the product conditions become true.

The goldfish product does create additional boot-related files, but they are not members of the official `sdk-repo-linux-system-images.zip`:

| File / input | Role | ZIP classification |
| --- | --- | --- |
| `dtb.img` | `product/generic.mk` copies `data/etc/dtb.img` to `PRODUCT_OUT/dtb.img`. `BoardConfigCommon.mk` also sets `BOARD_INCLUDE_DTB_IN_BOOTIMG := false`. | **Outside the official ZIP member list.** Keep it in the raw product-output inventory for a custom boot path, but do not claim that `emu_img_zip` exports it. |
| `boot.img` | Normal boot image generated by the product build. | **Outside the official ZIP member list.** It is not used by the `emu_img_zip.mk` copy commands. |
| `vendor_boot.img` | Vendor boot container from which the internal vendor ramdisk is derived. | **Build input/internal dependency, not a ZIP member.** `core/Makefile` builds `ramdisk-qemu.img` from `INSTALLED_RAMDISK_TARGET` plus `INTERNAL_VENDOR_RAMDISK_TARGET`; it does not copy `vendor_boot.img` into the package. |
| `ramdisk.img` | Normal Android ramdisk input. | **Build input/internal dependency, not the final ZIP name.** The final ZIP member is the concatenated `ramdisk-qemu.img` renamed to `ramdisk.img`. |
| `vbmeta.img`, `super.img` | Inputs to `system-qemu.img` and `VerifiedBootParams.textproto`. | **Build inputs/internal dependencies, not direct ZIP members** of `emu_img_zip`. |
| raw `system.img`, raw `vendor.img` | Normal filesystem image outputs. | **Not the files selected by the official ZIP rule.** The package uses `system-qemu.img` and `vendor-qemu.img`, then renames them to `system.img` and `vendor.img`. |

For MeoMeo's managed package, the minimum direct composite set remains `kernel-ranchu`, `ramdisk-qemu.img`, `system-qemu.img` and `userdata.img` for the current loader contract. However, an export that is intended to be equivalent to AOSP's pinned emulator ZIP must additionally carry or account for `vendor-qemu.img`, `VerifiedBootParams.textproto`, `advancedFeatures.ini`, `encryptionkey.img`, `kernel_cmdline.txt`, `build.prop`, `source.properties`, `NOTICE.txt` and `data/`. `dtb.img`, `boot.img` and `vendor_boot.img` should be tracked as raw build/boot inputs with their own runtime decision; they should not be silently presented as standard ZIP members.
