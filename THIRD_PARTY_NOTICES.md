# Third-party notices

This file identifies third-party material that is intentionally kept beside
the MeoMeoPlayer source. It is a source notice, not a grant of rights to
redistribute Google packages, Android system images, emulator binaries, or
user-owned icon sources. The applicable upstream license or asset-specific
permission described below, and the repository's staging rules, still apply.

## Android Open Source Project

MeoMeoPlayer uses Android Open Source Project definitions and source-derived
interfaces at build time. The repository keeps only selected source overlays,
patches, provenance, pinned source test fixtures, and one emulator-controller
protobuf. It does not
vendor an AOSP checkout or its generated system images.

- Source project: <https://source.android.com/>
- Pinned guest manifest: `android-16.0.0_r4` (see `GuestOS/README.md` and
  `Scripts/build-android-guest.sh`).
- Emulator controller protobuf: `RuntimeBridge/proto/emulator_controller.proto`.
  That file retains the AOSP Apache License 2.0 header. Its exact source
  revision and digest are recorded in `RuntimeBridge/PROTO_SOURCE.json`.
- Four pristine SystemUI source fixtures are kept under
  `Tests/GuestOS/fixtures/systemui-r4-qs-baseline/` to verify actual patch
  application and output hashes. Their original AOSP Apache License 2.0
  headers are preserved; the license text is included in that directory.
  `origin.json` records the exact frameworks/base revision, Git blob IDs,
  and file digests. These are test inputs, not an Android image or a full
  AOSP checkout.
- AOSP-derived Android Engine/QEMU/gfxstream changes are patch files under
  `NativeRuntime/AndroidEngine/patches/`, `NativeRuntime/QEMU/Patches/`, and
  `GuestOS/patches/`. The patches are applied to a separately obtained
  upstream checkout and do not replace the upstream project's notices.

When distributing a build that contains AOSP-derived components, obtain the
matching upstream notice files from the exact source checkout used for that
build and ship them with the distribution. Do not treat the repository's
patch provenance as a substitute for those notices.

## QEMU, gfxstream, ANGLE, and related build inputs

The host-engine build scripts fetch or consume separately managed upstream
projects. Their source licenses remain the licenses of those projects. The
repository contains project-local changes and source references only:

- QEMU: <https://www.qemu.org/> and the pinned source information in
  `NativeRuntime/QEMU/README.md`.
- Android gfxstream: <https://android.googlesource.com/platform/hardware/google/gfxstream>
  and the baseline/patch records under `GuestOS/graphics/` and
  `NativeRuntime/AndroidEngine/patches/`.
- ANGLE: <https://chromium.googlesource.com/angle/angle/>; the build records
  the source baseline when an ANGLE-related patch is applied.

No compiled QEMU, gfxstream, ANGLE, or Android system-image artifact is a
source-tree dependency. Build outputs, local checkouts, and generated
provenance containing machine paths are excluded by `.gitignore` or must be
left out of a release staging area.

## Phosphor Icons

The macOS host includes a subset of Phosphor Icons Core 2.1.1, converted from
the official vector assets to PDF for native rendering. The source commit,
conversion details, per-file hashes, and the complete MIT text are recorded in
`Packaging/ThirdPartyNotices-Phosphor.txt` and
`Sources/OrbitApp/Resources/Phosphor/LICENSE.txt`.

- Project: <https://github.com/phosphor-icons/core>
- License: MIT
- Pinned commit: `2b75f3ad12b420c9504ef05df8d2564a28f8500e`

Keep the copyright and permission notice with any redistribution of the
included icon assets.

The Android guest also uses the official Bold assets from this same pinned
commit, converted to native VectorDrawable resources. Home's source hashes
and conversion record are in `GuestTools/MeoMeoHome/ASSET-SOURCES.md`; SystemUI's
per-resource provenance is in `GuestOS/systemui/phosphor/provenance.json`.
Each subtree retains the MIT license. These icons replace product-controlled
system glyphs, while installed third-party application artwork remains owned
by its respective publisher.

## Arcticons artwork

The retained legacy MeoMeoHome utility glyphs are derived from the Arcticons
icon pack. The current launcher uses Phosphor instead. The unmodified legacy
SVG sources and their attribution are retained at
`GuestTools/MeoMeoHome/assets/arcticons/`.

- Project: <https://github.com/Arcticons-Team/Arcticons>
- Pinned commit: `90a4343510f35e33421f0a41df5debc29c3604d1`
- Icon artwork: CC BY-SA 4.0
- Repository code: GPL-3.0
- Local records: `ATTRIBUTION.md` and `LICENSE`

Any redistribution that includes these assets must preserve the attribution,
follow CC BY-SA 4.0 for the artwork, and respect the upstream repository's
GPL-3.0 terms for any code covered by that license. The app's own launcher
code does not change the upstream license of the artwork.

## User-provided artwork

The `Player.icon` and `Device.icon` Icon Composer sources are user-authored
assets. If they are copied into `Packaging/Icons/`, they remain user-owned
unless the owner explicitly chooses another license. Preserve their layered
Icon Composer structure and appearance variants.

The requested default wallpaper,
`jeremy-bishop-rqWoB4LFgmc-unsplash.jpg`, is tracked to the Unsplash photo URL
<https://unsplash.com/photos/rqWoB4LFgmc> and the photographer Jeremy Bishop.
The official [Unsplash License](https://unsplash.com/license) grants a free,
worldwide license to download, copy, modify, distribute, and use Unsplash
images for commercial or non-commercial purposes, without requiring
attribution. Attribution is appreciated, so the suggested credit is “Photo
by Jeremy Bishop on Unsplash.” This permission does not cover selling an
unmodified image or compiling Unsplash images into a competing service, and
it does not automatically resolve separate rights for recognizable people,
brands, or other copyrighted works visible in a photograph. Keep the source
URL and the relationship between the original download and any resized or
cropped app asset in the release record. The supplied source file audited
here is a 3648×5472 JPEG with SHA-256
`1d5afe1c57a9ccb75c59d6fa7dc5727c2cc8f0733a72735ffac9ea5d6518dad1`;
an app asset transformed from it should record its own hash.

## Google packages and signed guest material

Google Play Store, Google Play services, Google Services Framework, their
signing keys, and the associated image or APK bundle are operator-provided
inputs. They are deliberately absent from this source tree. The scripts accept
an external bundle and record hashes/provenance without copying the APKs into
Git. Never commit or publish:

- `com.android.vending`, `com.google.android.gms`, or `com.google.android.gsf`
  APKs;
- platform/release keys, keystores, certificates paired with private keys, or
  AVD/userdata images;
- packaged `.meomeosystem` releases containing those files; or
- runtime tokens, account credentials, Azure state, SSH private keys, or
  cloud-host logs.

## MeoMeoPlayer source license status

The original MeoMeoPlayer source code owned by Nguyen Duc Nhat is licensed
under MIT as described in the root `LICENSE`. The grant covers original
project source code only. It does not cover files with separate SPDX or
upstream terms, third-party assets, user-owned icon sources, trademarks,
Google packages, signed images, or user data.

Selected RootProbe, MeoMeoRoot, RootManager, PerformanceProbe, and graphics
probe sources carry Apache-2.0 notices. The controller protobuf retains its
AOSP Apache-2.0 header. The renderer bridge at
`NativeRuntime/AndroidEngine/src/backend_renderer_state.cpp` carries
`GPL-2.0-only`. Preserve every existing file-level notice. Phosphor and
Arcticons have their own asset terms listed above.

`Packaging/Icons/Player.icon` and `Packaging/Icons/Device.icon` are
owner-controlled artwork. The root MIT license does not grant permission to
redistribute these source assets. The wallpaper permission is specific to the
Unsplash image and does not extend to other artwork or software.

The root MIT grant is not a license for complete binary bundles. Follow the
license and notice terms of all components included in each build. The
Google-enabled image and Google APK bundle remain operator-provided and are
not included in the source package or AOSP-only release.
