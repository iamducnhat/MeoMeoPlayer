# Identity support in a stock Android Emulator guest

`VirtualSIMCompiler` implements the part of the requested identity bundle that
the stock Android Emulator modem simulator exposes as an ICC profile. It is a
staging compiler, not a general Android identity or trust compiler.

The source template is read from the selected system image, normally:

```text
<system-image>/data/misc/modem_simulator/iccprofile_for_sim0.xml
```

The installed API 36 Google APIs ARM64 image uses this layout. Older image
layouts that expose the same profile under `data/etc/` are accepted as a
compatibility path. The SDK image is read only. The compiler writes
`iccprofile_for_sim0.xml` below the caller's private per-AVD output directory;
it refuses an output directory inside the system image.

## Public API and launch boundary

```swift
let profileURL = try VirtualSIMCompiler.prepare(
    identity: device.identity,
    image: selectedImage,
    outputDirectory: avdRuntimeDirectory
)
```

The result is `nil` when `iccid`, `imsi`, and `phoneNumber` are all empty. When
one or more are present, the returned URL is the compiled artifact that the
stock emulator launch layer can pass as:

```text
-icc-profile <profileURL>
```

The Android Emulator option table defines `icc_profile` as “Use icc profile
from specified file”; the emulator accepts the dashed spelling because its
option parser maps dashes to underscores. The QEMU glue then copies the image's
`modem_simulator` directory into the AVD and overwrites its
`iccprofile_for_sim0.xml` with the requested file. See the official option
definition and copy/overwrite path:

- [AOSP emulator command-line options](https://android.googlesource.com/platform/external/qemu/+/430b0d497ee9495d6c20e99b4d729c636d6df86c/android/android-emu/android/cmdline-options.h)
- [AOSP modem-simulator configuration setup](https://android.googlesource.com/platform/external/qemu/+/refs/heads/emu-32-release/android-qemu2-glue/main.cpp#786)

`phoneNumber` has two supported stock-emulator paths with different roles:

1. The compiler updates the template's `EF_MSISDN` record when that record is
   present. This is the SIM-record representation of the line number.
2. The runtime launch layer may also pass the same value as
   `-phone-number`. This is an independent emulator modem setting and must be
   reported as a separate staged input. The option is present in the upstream
   emulator option table; it is not inferred from the XML rewrite.

The compiler must run while the AVD is stopped and before launch. Rewriting a
private output file cannot change a modem that is already running. The runtime
should record a new compiled/staged revision and apply it at the next boot.

The Android serial follows a separate boot-property path. The pinned emulator
accepts `-android-serialno <value>` and validates the value as 7-bit ASCII
matching `^[a-zA-Z0-9._-,]+$`; the engine then emits `androidboot.serialno` in
the userspace boot properties. MeoMeo's ADB transport serial remains
`emulator-<console port>` and must not be replaced by the saved profile serial.
The host runtime validates and stages a non-empty `DeviceIdentity.serial` with
that option. This is a staged launch input; the guest must still be queried for
`ro.boot.serialno` and any framework serial API before the value is reported as
`observed`.

## Fields and transformations

| Requested field | Template operation | Result status | Boundary |
|---|---|---|---|
| `iccid` | Updates `<CCID>` under `EF_ICCID` and the normal `B0` response when that response exists. The response is swapped BCD, as required by EF_ICCID. | `compiled` after the private XML is written; `staged` after `-icc-profile` is passed | Shape validation does not allocate a carrier ICCID or prove that a real SIM service accepted it. |
| `imsi` | Updates `<CIMI>` under `EF_IMSI`. | `compiled` / `staged` | Requires exactly 15 decimal digits and a prefix equal to the configured MCC plus MNC. |
| `phoneNumber` / MSISDN | Updates the first `EF_MSISDN` linear-fixed record (`SIMIO cmd=B2 p1=1`) using the Android ADN called-party BCD layout. Alpha/tag bytes outside the 14-byte footer are preserved. | `compiled` / `staged` | The runtime may additionally stage `-phone-number`; the compiler does not claim a framework getter result. |
| `mcc`, `mnc` | Used to validate an IMSI prefix. | `validated` only | This compiler does not generate a numeric-operator file or claim the operator name/registration state. |
| `imei1`, `imei2`, `imeisv` | No XML change. | `unsupported` | A valid digit/checksum shape is not a modem assignment. A custom radio/HAL path is required and is not implemented here. |
| `model` | No XML change. The managed guest product currently has a fixed product model; AVD skin/manufacturer metadata is not a guest `Build.MODEL` override. | `unsupported` | A per-instance guest product/property path is still required and must be verified through `Build.*`/`ro.product.*`. |
| `serial` | No XML change. The runtime stages the pinned emulator's `-android-serialno` boot option; this is distinct from the ADB transport serial. | `staged` until guest boot-property/framework observation | Read `ro.boot.serialno` and the permitted framework API in the running guest before reporting `observed`. |
| MAC, Android ID, GSF/App Set ID, EID, KeyMint/DRM IDs | No XML change. | `unsupported` or separately scoped | These values have different framework, userdata, provider, or hardware-backed authorities. They must not be represented by a SIM profile. |

The input checks are deliberately narrow and observable:

- ICCID: 19 or 20 decimal digits.
- IMSI: exactly 15 decimal digits; MCC is 3 digits, MNC is 2 or 3 digits,
  and the IMSI starts with `MCC + MNC`.
- MSISDN: 3 to 20 decimal digits, optionally prefixed with `+`, so it fits
  the stock 28-byte EF_MSISDN record. E.164 allocation and ownership are
  outside this local format check.

The compiler preserves all other XML elements and attributes by parsing the
template and changing only the supported nodes. It does not use `build.prop`,
does not edit an SDK image, and does not synthesize a hardware key or a Play
Integrity result.

## How to interpret diagnostics

The artifact lifecycle is explicit:

```text
requested identity
    -> compiled: private ICC XML exists and parses
    -> staged: runtime passed -icc-profile (and optionally -phone-number)
    -> observed: Android/ADB queries returned a value in the running session
```

`VirtualSIMCompiler.prepare` only establishes the first state. It cannot
establish the second until the runtime launches the emulator, and it cannot
establish the third at all. In particular, a successful XML rewrite does not
prove that `TelephonyManager` returns the requested value, that a permissioned
caller can read it, or that Google Play services/Play Integrity accepts the
guest as a certified physical device. The same distinction applies to the
serial launch option: passing `-android-serialno` establishes `staged`, not
that `ro.boot.serialno`, `Build.getSerial()`, or another framework surface
returned the requested value.

## Remaining identity boundaries

The current guest product declares `MeoMeoPlayer` as its fixed brand,
manufacturer, and model. The host's AVD `hw.device.*` fields select emulator
metadata/skin and do not by themselves rewrite those Android product
properties. A maintainable custom-model implementation therefore needs a
per-instance guest property/product path and an observed `Build.*` acceptance
probe; it must not use a generic property presentation as proof of device
identity.

The pinned modem simulator exposes the stock ICC profile and phone-number
interfaces described above, but it has no per-instance IMEI1/IMEI2/IMEISV
setter. IMEI support remains an engine plus guest radio/RIL/HAL task, including
slot mapping and TelephonyManager verification. A property-only value is not a
modem assignment. No attestation key, Play Integrity result, or hardware-backed
identity is created by this profile compiler.

## Official profile references

The profile shape and the special `<CCID>`/`<CIMI>` nodes are shipped in the
official Android Emulator system-image sources:

- [Google APIs ICC profile template](https://android.googlesource.com/platform/prebuilts/android-emulator-build/system-images/+/refs/heads/main/generic/system-images/android-31/google_apis/arm64-v8a/data/misc/modem_simulator/iccprofile_for_sim0.xml)
- [AOSP `AdnRecord` EF_MSISDN encoding](https://android.googlesource.com/platform/frameworks/opt/telephony/+/master/src/java/com/android/internal/telephony/uicc/AdnRecord.java)
- [Android Emulator command-line documentation](https://developer.android.com/studio/run/emulator-commandline)

The exact API level and emulator binary still matter. A template that lacks a
required `EF_ICCID`, `EF_IMSI`, or `EF_MSISDN` node fails with a concrete
compiler error instead of silently reporting a value that the guest cannot
read.
