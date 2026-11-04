# Android runtime storage contract

MeoMeoPlayer uses the Android emulator's first-boot userdata rules as the
storage contract for each AVD. The host must validate the same effective data
partition size that the child will use.

The upstream emulator source documents the relevant behavior in
[`android-qemu2-glue/main.cpp`](https://android.googlesource.com/platform/external/qemu/+/emu-master-dev/android-qemu2-glue/main.cpp):

- For API level 24 and later, or when the Play Store image feature is enabled,
  the emulator applies a 6 GiB minimum data partition on first setup.
- It writes that effective size back into `config.ini`.
- Before creating userdata, it reserves `1.2 × disk.dataPartition.size` and
  reports a fatal error when the host path has less free space.

The host follows that policy explicitly. A requested data partition below the
6 GiB floor is rejected before an AVD directory or configuration is created;
the host does not silently rewrite the device setting. For an accepted request,
the value written by `AndroidRuntime` and the free-space preflight use the same
requested size. The preflight reserves the same 1.2 safety factor and runs
before ADB or QEMU is started.

The managed `userdata.img` is an initial seed image. Its physical file size is
not the effective writable partition capacity and must not be used as a proxy
for the 6 GiB emulator floor. The host therefore does not infer the policy
from the seed's raw byte length.

When an emulator that predates or bypasses the host preflight reports the known
userdata-space fatal, the complete stdout/stderr line remains in Runtime Log.
The startup surface receives only the short available/required/shortfall
message and a Runtime Log action, without displaying the raw path or startup
header.

The focused coverage is in `AndroidRuntimeIdentityTests` for the API 36 floor,
pre-AVD rejection, and 1.2 budget, and in `AndroidRuntimeStartupFailureTests`
for the bounded fatal parser and user-facing copy.
