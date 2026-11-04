# MeoMeoPlayer build and packaging

MeoMeoPlayer is a native macOS SwiftUI application whose product Android route
is one verified `MeoMeoAndroid.meomeosystem` package. The package binds the
ARM64 host engine, Linux AOSP `meomeo_arm64` userdebug guest, platform-tools,
the selected Google-prebaked or audited AOSP-only distribution and their
provenance/hashes. Google-containing packages remain local operator inputs;
release assets follow [Android-Distribution.md](Releases/Android-Distribution.md).
The app build creates the macOS control plane. A unified release embeds a
verified AOSP-only managed package built separately. Startup never overwrites
an installed package. The package requires macOS 27 or newer and uses Swift
language mode 5. The build scripts choose the Swift toolchain through `xcrun`,
so a broken `swift` shim or an unrelated swiftly toolchain cannot silently
change the compiler used by the build.

## Prerequisites

- macOS 27 or newer on Apple Silicon. Earlier macOS versions are unsupported.
- Xcode with a selected developer directory that provides `xcrun swift`,
  `swiftc`, and `codesign`.
- A working native SwiftUI product named `MeoMeoPlayer` in `Package.swift`.
- A verified `MeoMeoAndroid.meomeosystem` package installed through the
  Runtime settings flow or present at
  `~/Library/Application Support/MeoMeoPlayer/Systems/`.
- For package production, a Linux AOSP `meomeo_arm64` Android 16 userdebug
  output, the project-owned ARM64 host engine and platform-tools, and the
  appropriate distribution inputs described in
  [ManagedAndroidSystem.md](ManagedAndroidSystem.md). The Google variant needs
  its external prebaked bundle; an AOSP-only release needs the explicit
  Google-excluded build and its distribution audit instead. The package contract is
  defined in source and requires same-guest root capability for acceptance.
  The [README](../README.md) reports the retained runtime measurements. Check
  each report for the exact package and build under test. A historical result
  does not establish acceptance of a different artifact.
- Network access for the first `Scripts/embed-python.sh` run so uv can fetch
  the pinned macOS arm64 CPython distribution and binary runtime wheels.
- For building the host app, an Android SDK with `aapt2` and `apksigner`, and
  current platform-signed Home and Root APK resources. These are development
  inputs; the installed managed product does not require a separate SDK.

The normal product install does not download an Android SDK or let a user pick
an API/system image/host engine. `ManagedAndroidSystem` verifies the package's
manifest, inventory, provenance and hashes before a new device can start.
Existing SDK-backed sessions may have a read-only legacy recovery path for
engineering diagnosis; SDK discovery and image installation are not a new
device setup route and are not required for the managed product.

## Build a unified release

Build the Android package separately, then pass its absolute path to the app build:

```sh
MEOMEOPLAYER_MANAGED_SYSTEM_PACKAGE=/path/to/Android-AOSP.meomeosystem \
  Scripts/build-app.sh
```

Only an audited AOSP-only distribution is accepted. The build verifies its
complete inventory and provenance, then embeds it at
`Contents/Resources/OrbitAppResources/MeoMeoAndroid.meomeosystem` before signing
the enclosing app. The package's own executable bytes and signatures remain
unchanged. `MeoMeoPlayerBuildInfo.json` identifies the included package and its
manifest hash. Omitting the variable retains the development app build without
an embedded Android image.

If the canonical system is absent when the manager starts, it installs that
system transactionally from the bundled package. An existing system takes
precedence, including a local operator-provided Google image. An invalid
existing system requires explicit repair; startup does not replace it. This
installation does not start a VM. Child instance apps share the manager's
resources and do not copy the bundled Android image into each child app.

The downloadable DMG contains the app with its Android image. Copy the app to
`/Applications` before starting it so generated instance apps can keep a stable
manager path. Ad-hoc signing and a valid resource seal do not constitute
notarization or Gatekeeper acceptance. The release record must include the
exact artifact checksum, matching source materials and runtime verification.

## Build the development app

From the repository root, run the repository-relative script:

```sh
Scripts/build-app.sh
```

When running from another working directory, substitute the path to your own
checkout. Do not copy a machine-specific checkout path from this document:

```sh
MEOMEOPLAYER_REPO=/path/to/MeoMeoPlayer
"$MEOMEOPLAYER_REPO/Scripts/build-app.sh"
```

Use `--debug` for an unoptimised development build. Use `--clean` when a
SwiftPM cache or toolchain change requires a clean package rebuild:

```sh
Scripts/build-app.sh --debug
Scripts/build-app.sh --clean
```

The host build validates both Android APKs before invoking SwiftPM. Their
package/version must match the canonical Home and Root source manifests;
their signatures, common signing certificate and compiled resources must
also pass. A missing or stale APK stops assembly. The proof is bundled as
`Contents/Resources/MeoMeoAppResourceValidation.json`. The Python-only
diagnostic option does not bypass this APK contract.

The APK files are generated inputs and are not committed. Rebuild them with
the platform key/certificate matching the managed image. Keep signing inputs
outside the checkout, and keep generated sidecars outside it as well:

```sh
APK_OUT="$HOME/Library/Developer/MeoMeoPlayer/GuestAppBuild"
mkdir -p "$APK_OUT"
Scripts/build-home.sh --output "$APK_OUT/MeoMeoHome.apk" \
  --platform-key "$MEOMEO_PLATFORM_KEY" --platform-cert "$MEOMEO_PLATFORM_CERT" \
  --expected-cert-sha256 "$MEOMEO_EXPECTED_CERT_SHA256"
Scripts/build-root-manager.sh --output "$APK_OUT/MeoMeoRoot.apk" \
  --platform-key "$MEOMEO_PLATFORM_KEY" --platform-cert "$MEOMEO_PLATFORM_CERT" \
  --expected-cert-sha256 "$MEOMEO_EXPECTED_CERT_SHA256"
install -m 644 "$APK_OUT/MeoMeoHome.apk" Sources/OrbitApp/Resources/MeoMeoHome.apk
install -m 644 "$APK_OUT/MeoMeoRoot.apk" Sources/OrbitApp/Resources/MeoMeoRoot.apk
```

Set those three signing variables from the image operator's verified signing
inputs before running the commands. A development keystore does not establish
platform-signing compatibility with an existing image. Source-manifest version
validation also does not prove that a future guest with a higher Root version
can accept an older host bundle's update; the current updater still checks
the exact bundled APK digest and reports a failed replacement.

After the preflight, the script performs these steps:

1. Build the `MeoMeoPlayer` executable with the Xcode-selected `xcrun swift` toolchain.
2. Assemble `~/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app` with `CFBundleIdentifier` set to
   `dev.meomeoplayer.emulator` and display name `MeoMeoPlayer`. Compile the
   user-authored `Packaging/Icons/Player.icon` and `Device.icon` with Xcode 27's
   `actool`. The manager uses the Player catalog; each generated instance
   receives only the small Device icon catalog and `.icns`, while runtime
   resources remain shared through the manager.
3. Copy SwiftPM resource bundles and `Sources/OrbitApp/Resources` when they
   exist.
4. Copy the bridge source into
   `Contents/Resources/RuntimeBridge`, excluding tests, Python caches, the
   bootstrap venv, and the standalone runtime source tree.
5. Copy the validated standalone Python tree, when present, to
   `Contents/Resources/RuntimeBridge/python`. The generated relative
   `run-runtime-bridge.sh` launcher selects this interpreter first. The
   development venv is only copied as a fallback when the standalone tree is
   unavailable, so a normal bundle has no latent Homebrew Python dependency.
6. Write `Contents/Resources/MeoMeoPlayerBuildInfo.json` with the configuration,
   source revision, bridge/runtime state, interpreter path, and the actual
   bundled Android package metadata. Proprietary MuMu assets remain excluded.
7. Apply and verify a development ad-hoc signature using
   `Packaging/Orbit.entitlements`.

The output is:

```text
~/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app/
```

The executable remains at the SwiftPM `.build` bin path as well. The app
bundle is a local development artifact; it is not a distribution package.

Build and QA receipts under the private checkout, including records in
`Documentation/PrivateRecovery/`, are operational evidence rather than build
inputs. They can contain local package membership, image, SDK, and machine
paths, so they are intentionally retained only for the private engineering
record. They are not a portable public-release artifact; a future public
staging review must exclude or sanitize them without treating their historical
runtime claims as a reproducibility guarantee.

## Managed Android runtime boundary

The product runtime starts only after `ManagedAndroidSystem` has verified one
immutable `.meomeosystem` package. The package contains the host engine,
Linux AOSP guest, platform-tools/ADB and the selected distribution's provenance.
An AOSP-only package has no Google build input. The
default install location is
`~/Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem`;
`ORBIT_DATA_DIR` may redirect that store during development.

`AndroidRuntime` prepares MeoMeoPlayer-owned per-instance userdata and lifecycle
state, then binds the instance to the verified package's engine, guest image
and ADB tools. It owns start, stop, pause, resume, snapshot and stale-session
cleanup. A new device does not enumerate a local SDK, install an image, or
switch to a separate source-engine backend. The managed package's guest/root/
Store path is still an acceptance workstream; package verification alone does
not prove that those services have booted or that an external game or integrity
service accepts the device.

`DisplayBridge` and `RuntimeBridge` provide the native display/input boundary:
the bridge resolves the emulator's discovery token and prefers serialized MMAP
screenshots. Swift copies each mapped frame into owned storage and ACKs it
before the next capture. The RGBA pipe remains a fallback. Touch/key/clipboard
commands use the same session. `ADBClient` keeps commands scoped to the selected serial and
server port and exposes root status, package/process diagnostics, logcat,
maps, and bounded read-only process-memory reads.

These are implemented code paths, but an implementation path is not the same
as a successful managed-package integration. The authoritative end-to-end
artifact is the report for the exact guest/package named in the run. Read its
current status and per-step fields for boot, actual UID, native frames,
touch/Unicode input, clipboard, bounded memory and snapshot restoration. An
older SDK/debug report remains evidence for that historical backend only; it
does not establish managed-package readiness. Only `status: passed` establishes
that the entire named smoke finished successfully, and a self-owned probe does
not establish acceptance by a game or an external integrity service.

For the current memory boundary, `ADBClient.readMemory` permits a single
read-only `/proc/<pid>/mem` request up to 1 MiB. It requires a matching host
session epoch and guest boot ID, a live process start-time check, a current
`/proc/<pid>/maps` generation, and a readable mapped range. Process writes,
injection, or an unbounded memory dump are not part of this interface.

### Legacy SDK recovery

The source retains a narrow compatibility path for recovering an already-owned
legacy SDK session while diagnosing an older installation. That path may read
the SDK location recorded by the old session, but it does not create a new
product device, install packages, or replace the verified managed package.

## RuntimeBridge Python boundary

The project-local bootstrap environment is created by:

```sh
RuntimeBridge/bootstrap.sh
```

That command installs the development-only `grpcio` and `grpcio-tools` tools
in `RuntimeBridge/.runtime-venv`. It is not the interpreter used by a normal
packaged app. Provision the relocatable runtime with:

```sh
Scripts/embed-python.sh
```

The script installs Astral's macOS arm64 `python-build-standalone` CPython
distribution through the project-local uv bootstrap environment, then installs
only the pinned runtime dependencies from
`RuntimeBridge/python/runtime-requirements.txt` (`grpcio` and `protobuf`).
`grpcio-tools` and uv stay in the bootstrap environment because they are
development/protobuf-generation tools rather than bridge runtime dependencies.
The current provisioned runtime is CPython 3.13.16, distribution
`cpython-3.13.16-macos-aarch64-none`, approximately 108 MB including the
runtime wheels and license files.

The source runtime layout is:

```text
RuntimeBridge/python/bin/python3.13
RuntimeBridge/python/cpython-3.13.16-macos-aarch64-none/
RuntimeBridge/python/runtime-requirements.txt
RuntimeBridge/python/licenses/
```

The app bundle layout is:

```text
MeoMeoPlayer.app/Contents/Resources/RuntimeBridge/runtime_bridge.py
MeoMeoPlayer.app/Contents/Resources/RuntimeBridge/generated/
MeoMeoPlayer.app/Contents/Resources/RuntimeBridge/python/bin/python3.13
MeoMeoPlayer.app/Contents/Resources/RuntimeBridge/run-runtime-bridge.sh
```

`Scripts/embed-python.sh` checks that the native Mach-O files under the
runtime have no `/opt/homebrew`, `/Cellar`, or `/usr/local/opt` dependency,
that all runtime symlinks are relative, and that grpc/protobuf generated-stub
imports still work after copying the whole tree to a temporary directory. The
script also includes the upstream python-build-standalone license and records
the distribution build in `RuntimeBridge/python/README.md`.

The packaging script signs nested CPython and extension Mach-O files before
signing the enclosing development app. `MeoMeoPlayerBuildInfo.json` records
`runtime_python_self_contained: true`,
`runtime_python_bundled: true`, and the exact resource path when this runtime
is present. The host-interpreter fields are empty in this mode; the
Homebrew-linked project venv is not copied into the app.

Both the Swift bridge and generated shell launcher invoke Python with `-B`.
This prevents imports from creating `__pycache__` files inside the signed app
resources. Direct diagnostics that import bundled modules must also pass
`-B`, including isolated checks such as `python3.13 -I -B -c ...`; `-I` alone
does not disable bytecode writes. Verify the app signature again after a
packaged-runtime check so an import cannot silently invalidate its resource
seal.

The Swift display bridge must select the bundled bridge and a compatible
interpreter when running outside the checkout. During development its
environment overrides remain available:

```text
ORBIT_RUNTIME_BRIDGE=/path/to/runtime_bridge.py
ORBIT_RUNTIME_PYTHON=/path/to/python
```

The generated shell launcher is a packaging resource and is not itself used
as a Python interpreter by `DisplayBridge`.

## Tests

Run the SwiftPM test target with:

```sh
Scripts/run-tests.sh
```

Run one test or test-name pattern:

```sh
Scripts/run-tests.sh --filter EmulatorCoreTests/testExample
```

The test script also resolves Swift through `xcrun` and fails early when the
package or toolchain is unavailable.

## Signing and permissions

The development app is signed ad hoc (`codesign --sign -`) so macOS can verify
the local bundle structure and its embedded entitlement file. The entitlements
cover the project’s intended local boundaries: Hypervisor access for the VM
runtime, outbound networking, user-selected file locations, and optional
guest camera, microphone, and location devices. The package does not add
`com.apple.security.cs.disable-library-validation` or a private signing
identity.

`codesign --verify --deep --strict` is required to pass. `spctl` may reject an
ad-hoc app; the build reports that result and deliberately does not turn it
into a false notarization claim. There is no App Store, Developer ID, or
notarization guarantee in this workflow. A real distribution build needs its
own Apple signing identity, hardened-runtime review, notarization submission,
and installation testing.

## Resource boundary

The packaging script is intentionally explicit about what is included. It
may copy project-owned SwiftPM resources, the RuntimeBridge source, and the
validated standalone `RuntimeBridge/python` tree. It does not copy Android
system images, guest disks, MuMuPlayer binaries, MuMu proprietary resources,
Google credentials, attestation key material, or a host Python framework.
Those items are outside the native app packaging contract and must not appear
in a distributable `.app` by accident.

## Troubleshooting

If the command uses an unexpected compiler, inspect:

```sh
xcrun --find swift
xcrun swift --version
xcode-select -p
```

If packaging stops before SwiftPM, check that `Packaging/Info.plist`,
`Packaging/Orbit.entitlements`, and the Apple
tools listed above exist. If SwiftPM reports a missing target or resource,
finish the corresponding source workstream before packaging; the script does
not fabricate source files or input resources.

## Documents / Finder metadata on this host

If codesign reports a resource fork or Finder information, build outside a synced Documents folder:

```sh
ORBIT_BUILD_DIR="$HOME/Library/Developer/MeoMeoPlayer/Build" Scripts/build-app.sh --debug
```

The script clears copied extended attributes before signing. Some Finder or sync providers immediately add FinderInfo back under Documents; an output directory outside that provider avoids the race. The locally installed development app path is `~/Applications/MeoMeoPlayer.app`. It uses an ad-hoc signature.
