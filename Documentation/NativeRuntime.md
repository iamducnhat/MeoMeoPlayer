# Native runtime development and the managed product boundary

The product start path is one verified `MeoMeoAndroid.meomeosystem` package.
`ManagedAndroidSystem` checks its `system.json`, complete inventory, guest and
host provenance, engine/ADB/image hashes, fixed API 36 ARM64 identity and the
prebaked Google build-input record before `AndroidRuntime` can start a new
device. New starts do not discover a local SDK, enumerate SDK images, or fall
back to a separate source-engine chooser. The package is installed at
`~/Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem`
unless `ORBIT_DATA_DIR` is used for development.

The source implementation and the currently installed app are separate
states. An older app binary can remain open or installed until a new package
is built and installed; repository changes do not retroactively change that
binary. The managed package itself is not product-ready yet: the Linux AOSP
guest has not been independently built and booted, and app-facing root, Store
functionality and Play Integrity remain unverified.

This document keeps the independent HVF/QEMU and Android host-engine work as
engineering evidence. It does not turn a host build or a debug-image smoke
run into managed product readiness. It does not reuse user AVDs, MuMu assets,
existing ADB servers or current VM data for a new product start.

## Implemented components

`NativeRuntime/Hypervisor` is project-owned C++ and AArch64 assembly that uses
Apple Hypervisor.framework directly. Its selftest creates a VM and vCPU, maps
16 MiB of guest RAM, handles UART MMIO traps, reads a guest-written sentinel,
observes HVC completion, and destroys the VM. The report explicitly describes
a bare-metal guest, rather than an Android boot.

```sh
Scripts/build-native-hvf.sh --run --report output/native/hvf-report.json
```

`Sources/EmulatorNative` implements file manifests, SHA-256 validation, resource
limits, an ARM `virt`/HVF launch plan and a Unix-socket QMP client. QMP handles
capabilities, correlated replies, asynchronous events, pause/resume/quit and
bounded reads of explicitly approved physical RAM. Physical addresses are not
Android process virtual addresses; resolving the latter requires a separate
guest or introspection interface.

`NativeDiskOverlay` creates a private per-instance qcow2 disk backed by a
manifest-verified base. It rechecks both the base and the disk tool, refuses
existing output, and publishes a new overlay without replacing another file.
The actual source-built QEMU disk smoke writes 4 KiB through QMP/HMP to the
overlay, converts it back for byte verification, and confirms that the base
hash is unchanged. Its report is `output/native/qemu-disk-smoke.json`.

`MeoMeoRuntime` is a developer executable. It validates a prepared manifest or
launches one isolated bare-metal fixture, receives serial output, pauses the
guest, verifies its RAM sentinel, resumes it, quits and cleans up. It writes a
failure report if a runtime check fails. It cannot launch a commercial game.

```sh
xcrun swift build --build-system native --jobs 2 --product MeoMeoRuntime
.build/debug/MeoMeoRuntime verify /absolute/path/to/manifest.json
.build/debug/MeoMeoRuntime smoke /absolute/path/to/manifest.json output/native/qemu-report.json
# A separate fixture prepared with --with-disk is required for this command:
.build/debug/MeoMeoRuntime disk-smoke /absolute/path/to/disk-manifest.json output/native/qemu-disk-smoke.json
```

For a source Android smoke interrupted before its normal cleanup, the developer
CLI can recover only the temporary guest named in that smoke's report:

```sh
.build/debug/MeoMeoRuntime android-cleanup /absolute/path/to/bringup/smoke.json
```

The command derives the exact temporary runtime directory from the smoke UUID,
rejects user-library paths and symlinks, and verifies the persisted process and
AVD ownership before stopping it. It discovers the official ADB tool locally;
no executable path from the report is run. A stale report without a live owned
guest is a no-op, and failed-test data remains available for diagnosis.

## Source builds and guest assets

`Scripts/build-native-qemu.sh` builds the upstream QEMU host component from an
official source archive. It records source and build provenance. A successful
source build is a host component milestone; it does not supply Android drivers,
Android framework, root services or a renderer for Android games.

The QEMU 10.1.5 source build has now completed on the Apple Silicon host. Its
provenance is recorded at
`~/Library/Developer/MeoMeoPlayer/NativeBuild/qemu-10.1.5/build-provenance.json`;
the record identifies the verified release signature, source digest, AArch64
system-emulator target and HVF/headless configuration. The built engine then
passed the native bare-metal smoke path. The evidence is
`output/native/qemu-source-smoke.json`: it records a clean exit, UART output,
QMP stop/resume events, eight guest-written RAM bytes and runtime-directory
cleanup. This confirms the native QEMU/HVF control path only; it does not
confirm an Android boot or any Android application behavior.

After that build has completed, prepare the project's bare-metal fixture in a
new directory. This validates the built engine's digest and records its source
revision before creating `manifest.json`:

```sh
RuntimeBridge/python/bin/python3.13 Scripts/prepare-native-smoke.py \
  --build-provenance "$HOME/Library/Developer/MeoMeoPlayer/NativeBuild/qemu-10.1.5/build-provenance.json" \
  --output "$HOME/Library/Developer/MeoMeoPlayer/NativeBuild/smoke-artifact-01"
```

Android needs an Android-capable virtual board, kernel, vendor/device setup,
graphics transport and HALs. Upstream QEMU `virt` is the control/introspection
bring-up path. The AOSP Android Emulator/goldfish/gfxstream source build is the
separate Android host-engine engineering route. A Ranchu SDK image must not be
assumed to boot on unmodified upstream `virt`, and it is not a product fallback.

The managed product guest is the Linux-built `meomeo_arm64` Android 16
userdebug output described by [ManagedAndroidSystem.md](ManagedAndroidSystem.md).
That guest has not yet been built and booted independently on Linux. A source
host-engine build can therefore be useful for bring-up while still leaving the
managed package, Android root, Store, game compatibility and Play Integrity
unverified.

`GuestOS/device/meomeo/meomeo_arm64` now defines an Android 16 userdebug
product inheriting the official ARM64 goldfish board. Its Linux build entry
point is `Scripts/build-android-guest.sh`; it stages MeoMeoHome from the
project's guest tools and records image hashes plus a pinned source manifest.
The definition has not yet produced a custom Android image. It stops on
macOS before starting a full AOSP download.

## Android host-engine bring-up (engineering only)

`Scripts/build-android-engine.sh` and
`Scripts/finish-android-engine-bringup.py` are source-build and debug-image
bring-up tools. They do not add a product source-engine selector and they do
not change the managed product start contract. A normal new device still
requires the verified `MeoMeoAndroid.meomeosystem` package described at the
top of this document.

The bring-up coordinator verifies the receipt emitted by
`Scripts/prepare-android-engine.py` and a separate, matching
`AndroidEngineSmokeTests` report. The acceptance checks require observed UID 0,
a native MMAP frame, a complete 32-byte ELF read from the owned probe, native
touch and completed test cleanup. Artifact verification alone does not satisfy
this engineering gate. The default receipt and coordinator paths are under
`~/Library/Developer/MeoMeoPlayer/AndroidEngine/provenance/`, outside the
Documents folder.

Those checks are deliberately bounded to the source host artifact and its
debug-image smoke. They do not establish that the Linux AOSP guest in the
managed package boots, that root is app-facing there, or that Store, game
compatibility, Play Integrity or an external service accepts the product
runtime. An in-progress host build supplies no Android boot result. The
engineering smoke result is recorded in
`output/native/android-engine-smoke.json`; its presence is not a managed
package readiness signal. The same verifier can run without starting another
VM:

```sh
.build/debug/MeoMeoRuntime android-verify /absolute/path/to/receipt.json /absolute/path/to/acceptance.json
```

An engineering source session pins its resolved host artifact and receipt so
diagnostics remain reproducible. That pinning does not authorize a product
start, select an SDK image, or replace the managed package. If a receipt or
smoke report is stale, the engineering flow points back to its provenance and
recovery location; it does not silently substitute a different runtime.

## Current display transport

The Android frontend now prefers unary MMAP screenshots when the selected
host engine supports them. Python sends metadata with an empty pixel payload.
The native reader copies the known mapped region into owned `Data` and ACKs
that sequence before Python requests another capture. CoreGraphics therefore
retains independent bytes while the shared buffer is reused. This reduces
pixel transport overhead; it is not zero-copy GPU presentation.

The attach test below is transport evidence for the owned debug/runtime path.
It is not evidence that the managed Android package has booted or that its
Store, root or Play Integrity path is complete.

The existing authenticated RGBA pipe is the fallback when MMAP is unsupported,
a frame is rejected, or an ACK expires. The opt-in native attach test requires
`usesSharedMemory == true` and has passed on the current owned API 36 debug
guest:

```sh
MEOMEOPLAYER_RUN_DISPLAY_ATTACH=1 xcrun swift test --build-system native --jobs 2
```

## macOS development installation

On a Documents folder managed by File Provider, Finder metadata can reappear
during signing. Build the app outside that folder and install the verified
bundle with an atomic swap:

```sh
ORBIT_BUILD_DIR="$HOME/Library/Developer/MeoMeoPlayer/AppBuild" Scripts/build-app.sh --debug
Scripts/install-development-app.sh
```

The installer keeps the previous bundle, verifies the staged signature and
does not stop an active Android session. An app that is already open keeps
running its loaded code until its next launch.
