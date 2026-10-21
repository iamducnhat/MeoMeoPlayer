# Runtime support boundary

The current Apple Silicon product path uses one verified
`MeoMeoAndroid.meomeosystem` package. A new device can start only after the
app has checked that immutable package's product identity, inventory,
provenance, and hashes. The package binds the ARM64 host engine, the Linux
AOSP `meomeo_arm64` userdebug guest, platform-tools/ADB, and the prebaked
Google build input. Package verification is a start gate; it does not by
itself prove a fresh boot, root route, Google sign-in, Store operation, Play
Integrity result, or acceptance by a third-party game.

## Legacy SDK recovery and engineering support

The source retains SDKInstaller for an already-owned legacy SDK session and for
explicit engineering diagnosis. SDKInstaller discovers a complete SDK, reads
installed ARM64 system images, lists image packages through the selected SDK's
sdkmanager, and can install one package only after the caller has selected it
and local license state is already accepted. The process boundary captures
sdkmanager output from both stdout and stderr for setup progress. This path is
not the normal new-device product route and must not reintroduce an SDK,
system-image, or host-engine chooser into that route.

The service does not start an emulator, create or mutate an AVD, accept a
license, run a global SDK update, or control an adb server. When the legacy
engineering path is used, its setup UI should show the installed images first,
prefer the existing root-oriented API 36 Google APIs image for a debug/root
probe when it is available, and let the user select a missing image before
calling the one-package install operation. The Play Store image and the 16
KB-page-size image are explicit choices; they must not be silently substituted
for the debug image.

## Capability states

`RuntimeSupport.sdkBackedPrototype` is the honest capability declaration for
the legacy SDK compatibility layer. It does not describe the current managed
package route:

| Area | State | Meaning |
| --- | --- | --- |
| Managed Android package | integrated | The current new-device path verifies one immutable `.meomeosystem` package and binds each instance to its host engine, guest image, platform-tools/ADB, and package provenance. Runtime acceptance still comes from the exact guest/package run. |
| Android SDK backend | integrated, legacy | SDK root and selected system-image setup has a real process and filesystem contract for an already-owned session or engineering probe. The emulator probe still has to pass before that session is called running. |
| Managed AOSP guest | package-bound | The verified package carries the pinned `GuestOS` product definition. Boot, root, Store, and other runtime claims must come from the exact run report; this document does not claim a fresh boot or root success. |
| Device identity | configOnly | UI values can describe a requested device profile. They do not prove that Android services accepted every identifier or that a physical security boundary was changed. |
| Google license | readOnlyObservation | Play Store/Google package state may be observed from the guest. A host setting cannot manufacture a Google Play license or certificate. |
| Play Integrity | readOnlyObservation | A guest verdict can be recorded when an app or service exposes it. The runtime does not claim, forge, or edit a Play Integrity verdict. |

The same boundary applies to certificate chains, hardware-backed key
attestation, Widevine, Play Protect state, Android ID, and advertising ID.
Those are observations or guest-generated values, not editable fields in an
identity bundle.

## Image and page-size choices

These choices apply to the legacy SDKInstaller path. The host machine reports
a 16 KiB macOS page size. That host fact does not force a guest image to use 16
KiB pages: the guest kernel and system image choose their own page-size ABI. An
Android image advertised as 16 KB should therefore be selected because the
target app needs that guest ABI, not because the Mac host has 16 KiB pages.
Conversely, an application with native libraries must be tested against the
exact guest image selected for the device.

An ARM64 system image is required by the legacy Apple Silicon SDK setup. The
package allowlist accepts only paths of the form
system-images;android-<version>;<variant>;arm64-v8a
and rejects x86, x86_64, arbitrary SDK packages, path components, and extra
sdkmanager arguments. Package metadata is read from the image's package.xml,
and the installer verifies that the metadata path matches the SDK
system-images directory before reporting it as installed.

## License flow

The legacy installer only reads $ANDROID_SDK_ROOT/licenses and image package
metadata. If the required license file is absent, installation stops with an
actionable error. The user must read the Android SDK terms and run
sdkmanager --licenses themselves, then retry the explicitly selected image.
No license prompt is answered through stdin and no license file is written by
the app. The managed `.meomeosystem` import path does not use this SDK license
flow.

The relevant Android tools are documented by Google:

- sdkmanager command-line tool:
  https://developer.android.com/tools/sdkmanager
- Android Emulator command-line options:
  https://developer.android.com/studio/run/emulator-commandline
- AVD and system-image management:
  https://developer.android.com/studio/run/managing-avds
- Android 16 KB page-size guidance:
  https://developer.android.com/guide/practices/page-sizes
- Play Integrity overview:
  https://developer.android.com/google/play/integrity/overview

These links describe the upstream tools and guest behavior. They do not turn
the legacy SDK backend into a custom MuMu-style product, and they do not
establish that a Google Play or Play Integrity result will be accepted for any
specific third-party app. For current managed-package acceptance, use the
report for the exact guest and package named by the run, such as
`output/runtime-smoke/report.json` when that artifact names the package under
review. The repository's README records historical b83 engineering evidence
and keeps product acceptance separate from those results; this document does
not add a new runtime claim.
