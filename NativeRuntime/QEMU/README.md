# Native QEMU runtime

This directory contains the source-build contract for MeoMeoPlayer's native
QEMU component. The build is deliberately kept separate from the Android SDK
emulator and from any user AVD. It downloads the official QEMU 10.1.5 source
archive, verifies the release signature when GnuPG is available, verifies the
archive digest, and builds an ARM64 system emulator for Apple Silicon.

The reproducible entry point is:

```sh
Scripts/build-native-qemu.sh
```

The script stores source material in
`~/Library/Caches/MeoMeoPlayer/Source` and the out-of-tree build/install in
`~/Library/Developer/MeoMeoPlayer/NativeBuild/qemu-10.1.5`. These locations
are intentionally outside the repository and outside Documents/File Provider.
The build uses Xcode's `clang`/`clang++`, Homebrew's `glib-2.0` and `pixman-1`,
and a task-local Meson/Ninja environment. The default is two build jobs;
`MEOMEOPLAYER_QEMU_BUILD_JOBS` may select 1–4. It does not launch a guest.
Apple ParavirtualizedGraphics is disabled: its legacy API is unavailable in
the macOS 27 SDK and it is not used by this headless ARM `virt` component.

The resulting binary is an upstream QEMU component with the following scope:

- `qemu-system-aarch64` with the `aarch64-softmmu` target and HVF accelerator;
- headless QMP operation, with Cocoa, GTK, SDL, VNC, OpenGL and VirGL host UI
  paths disabled;
- QEMU's ARM `virt` machine, virtio block/network/serial devices and the
  software `virtio-gpu` framebuffer path where supported by the configured
  target;
- `qemu-img` as the only auxiliary tool needed by the runtime packaging path.

This is a host runtime component, not an Android distribution. It does not
include an Android kernel, initramfs, system/data images, Google Play, an
Android guest agent, device identity, or Play Integrity material. Those remain
separate, capability-gated workstreams.

The netsim callback fix in `NativeRuntime/QEMU/Patches/` belongs to the
Android Engine checkout (`external/grpc` plus `external/qemu`), and is applied
by `Scripts/build-android-engine.sh`. The standalone upstream QEMU source used
by this script does not contain those Android Engine projects, so this script
does not apply that patch to an unrelated source tree. It can run the same
read-only final binary gate when a caller supplies matching link-map and
disassembly evidence:

```sh
MEOMEOPLAYER_QEMU_CALLBACK_LINK_MAP=/absolute/path/to/qemu-link-map.txt \
MEOMEOPLAYER_QEMU_CALLBACK_DISASSEMBLY=/absolute/path/to/disasm-invoke-object.txt \
MEOMEOPLAYER_QEMU_CALLBACK_EXPECTED_SHA256=... \
Scripts/build-native-qemu.sh
```

The gate is optional for this bare upstream component and fails closed when
only one evidence file is supplied. The Android Engine source patch, pinned
baseline, incremental consumer invalidation contract, and selected linker
owner requirement are recorded in `NativeRuntime/QEMU/Patches/README.md` and
`NativeRuntime/QEMU/Patches/provenance.json`.

The script writes `source-provenance.json` and `build-provenance.json` below
the task-owned build/cache roots. These records contain the exact archive
digest, source URL, signature status and key fingerprint, compiler/tool
versions, configure flags, and artifact digests.

The local 10.1.5 source build has completed and passed the project's ARM64
UART/RAM/QMP bring-up via `MeoMeoRuntime`. Build provenance is recorded at
`~/Library/Developer/MeoMeoPlayer/NativeBuild/qemu-10.1.5/build-provenance.json`;
the record includes the verified QEMU release signature, source digest,
`aarch64-softmmu` target, HVF accelerator and headless/PVG-disabled host
configuration. The report at `output/native/qemu-source-smoke.json` records the
engine digest, UART output, actual QMP pause/resume events, eight guest-written
RAM bytes, clean exit and runtime-directory cleanup. This remains a bare-metal
host-runtime milestone; no Android boot, Play Store behavior or Android app
compatibility is inferred from it.
