# Native ARM64 Hypervisor milestone

This directory contains the first project-owned runtime primitive for MeoMeoPlayer on Apple Silicon. It is deliberately a bare-metal selftest, not an Android image and not a Play Integrity implementation.

`guest_uart.S` is compiled by Xcode Clang for `aarch64-none-elf`. The payload is extracted from its ELF `.text` section by `Scripts/extract-elf-text.py`; no precomputed guest-success bytes are embedded in the host. `native_hvf.cpp` then:

1. creates a Hypervisor.framework VM and one vCPU;
2. allocates and maps 16 MiB of project-owned guest RAM;
3. runs the guest at IPA `0x0` with an explicit ARM64 PC/CPSR;
4. handles the guest's unmapped PL011-style UART byte stores as synchronous data-abort exits;
5. observes `HVC #0` as the completion exit;
6. reads and verifies the guest-written RAM sentinel at IPA `0x2000`; and
7. destroys the vCPU, unmaps/deallocates RAM, and destroys the VM.

The host watchdog uses `hv_vcpus_exit` so a guest that never reaches HVC cannot leave `hv_vcpu_run` blocked indefinitely. Every Hypervisor.framework failure is retained in the JSON report.

Build and run only this selftest with:

```sh
Scripts/build-native-hvf.sh --run
```

The executable and report are written under `.build/native-hvf/`. The executable is ad-hoc signed with `com.apple.security.hypervisor`; macOS may still require the normal local developer security policy. The implementation is based on the ARM64 declarations in the installed Xcode `Hypervisor.framework` headers (`hv_vm.h`, `hv_vm_allocate.h`, `hv_vcpu.h`, and `hv_vcpu_types.h`).
