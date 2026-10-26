# GPU0044 pointer and touch coexistence candidate

Status: **prepared candidate only**. The patch has not been applied to the
canonical QEMU checkout, compiled, linked, installed, or launched.

## Source finding

The pinned QEMU source is
`external/qemu/android-qemu2-glue/main.cpp` at QEMU revision
`f0c183f1cc7456ecd6f3607f2f47893768ae4334`. In
`initialize_virtio_input_devs`, the `VirtioMouse` branch currently chooses
`virtio-dual-mode-mouse-pci` and skips the following `else if` chain. That chain
is where the eleven `virtio_input_multi_touch_pci_1` through
`virtio_input_multi_touch_pci_11` devices are created when the screen supports
multitouch. Enabling mouse and dual-mode therefore suppresses the screen touch
devices.

The candidate adds the existing eleven-device loop inside the dual-mode mouse
branch, guarded by the same `androidHwConfig_isScreenMultiTouch(hw)` check. It
leaves the normal mouse branch, Tablet branch, rotary/keyboard/touchpad paths,
and the `1..VIRTIO_INPUT_MAX_NUM` display-device numbering unchanged. It does
not change `qemu-user-event-agent-impl.c`, input event scaling, GPU code, or
rendering mode.

The exact source preimage SHA-256 is
`54bacb3fe214e49a3410b376d3ae69380aeba47d54f8578a204b0972a0271ff8`; the
candidate postimage SHA-256 is
`764d50ec261dd5c17a0b0130d30a322b669d905bf0579570b1beab85b1a1750b`. The
patch SHA-256 and full inventory are in the adjacent provenance JSON.

## Existing managed QA workaround

The host source currently has an explicit QA-only workaround in
`Sources/EmulatorPlatform/AndroidRuntimeInputDevicePolicy.swift`. It passes the
mouse feature override and then appends all eleven QEMU `-device` arguments
after `-qemu`. That policy is useful for an A/B run before a native engine
rebuild. If this native candidate is later built and selected, the explicit
`-device` list must be removed or disabled for that run; keeping both owners
would request duplicate multitouch devices. This candidate does not edit that
policy.

## Build-path evidence

The retained command transcript is
`AndroidEngine/build/private-ninja-commands-20261017.txt`, SHA-256
`b9e66f98561e1018479782237b8994bd3533dd54204821c7343208c391b7e5be`.
It records the same `main.cpp` source compiled into two independent targets:

* standard: `CMakeFiles/qemu-system-aarch64.dir/android-qemu2-glue/main.cpp.o`
  at transcript line 6001, then relinked as
  `qemu/darwin-aarch64/qemu-system-aarch64` at line 6008;
* headless: `CMakeFiles/qemu-system-aarch64-headless.dir/android-qemu2-glue/main.cpp.o`
  at line 6239, then relinked as
  `qemu/darwin-aarch64/qemu-system-aarch64-headless` at line 6244.

This is a CMake/Ninja executable relink, not a static gfxstream archive
replacement. The canonical `AndroidEngine/build/objs` directory and its live
`.ninja_deps` graph are absent in the inspected workspace, so an incremental
compile is not currently proven eligible. The transcript is historical command
evidence, not a runnable build graph. A future bounded build must first stage an
isolated QEMU source overlay, obtain a matching live Ninja graph, compile both
`main.cpp` object targets, relink both executables, and verify the arm64 Mach-O
outputs before packaging.

The read-only helper is:

```sh
python3 Scripts/apply-gpu0044-pointer-touch-coexist.py \
  --qemu-root /absolute/path/to/external/qemu \
  --check
```

`--apply` is intentionally explicit and is not part of this candidate task.
The focused tests validate the target path, pinned revision, pre/postimage
hashes, patch application, eleven device names, and rejection of a changed
preimage without touching the canonical checkout.
