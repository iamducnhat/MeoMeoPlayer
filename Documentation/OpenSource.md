# Source and private-repository readiness

The private GitHub repository is
[`iamducnhat/MeoMeoPlayer`](https://github.com/iamducnhat/MeoMeoPlayer). Its private
visibility was checked through the GitHub API on 21 October 2026. This document
defines which source may be pushed and which build inputs and user data must
remain local or operator-provided. It does not choose a license for the
author's code. Build and runtime acceptance are tracked separately in
`Android16-Expressive.md` and `WorkQueue.md`.

GitHub's private visibility is an access control setting. It is not a software
license and it does not grant permission to redistribute third-party material.

## 2026-10-24 private readiness audit

The checked-out source was inspected with
`python3 Scripts/audit-public-repo.py --root . --json --strict`. The recorded
result was `status=pass` over 735 scanned files, with zero blocked artifact
findings and zero high-confidence secret matches. The same run reported 982
absolute user/host-path warnings and five credential-like assignment reviews
(`.github/workflows/build-android-guest.yml`, `Scripts/build-home.sh`,
`Scripts/build-root-manager.sh`, and two lines in
`Scripts/verify-native-qemu-callback-fix.py`). Those rows require a human
staging review; the scanner does not silently classify them as safe. The
absolute-path warnings are private operational evidence and must be removed or
rewritten before any public release.

The tracked `Documentation/PrivateRecovery/` records and dated QA evidence are
intentionally private operational material. They preserve exact local package
membership and engineering acceptance history and may contain machine paths,
image or SDK locations, and other recovery context. The private repository may
retain those records, but a future public staging allowlist must exclude or
sanitize them. They are not portable build inputs and do not establish public
reproducibility.

The tracked source contains the notices listed below, but still has no root
license: the Phosphor license files, Arcticons `LICENSE` and `ATTRIBUTION.md`,
and explicit Apache-2.0 SPDX headers in selected guest and probe sources. The
native renderer bridge at
`NativeRuntime/AndroidEngine/src/backend_renderer_state.cpp` carries an
explicit `GPL-2.0-only` header and is derived from the AOSP renderer path. It
must retain its complete notice and be included in the exact AOSP/gfxstream
notice review; choosing a future license for unlicensed MeoMeoPlayer files
does not relicense this source.

The artifact boundary is implemented, rather than inferred, by the build and
packaging scripts, and it has three distinct layers:

1. The source repository excludes generated APKs and other build outputs. A
   normal host-app build requires the generated
   `Sources/OrbitApp/Resources/MeoMeoHome.apk` and
   `Sources/OrbitApp/Resources/MeoMeoRoot.apk`; `Scripts/build-app.sh` validates
   them and copies the resources into
   `MeoMeoPlayer.app/Contents/Resources/OrbitAppResources`. Those APK bytes
   are therefore part of a local built `.app`, while remaining excluded from
   Git and regenerated from source and operator-owned signing inputs.
2. `Scripts/package-meomeo-system.py` creates a managed `.meomeosystem` by
   copying the verified host-engine archive, platform tools, guest emulator
   images, userdata and boot support files into the package. It also copies
   hash-bound provenance and resource-proof files. A normal Google bundle is
   supplied as an external hash-checked input; the script records that the
   Google components were prebaked by the Linux guest build and does not
   sideload the Google APKs at package time. The separate `--aosp-only` route
   requires a Google-excluded build and its explicit distribution audit;
   `--development-without-google` remains an engineering export. Neither route
   permits relabelling a Google-containing image. See the
   [Android distribution boundary](Releases/Android-Distribution.md).
3. Git remains the reviewable source boundary: source, patches, build recipes,
   manifest contracts, hash inventories and provenance schemas may be
   reviewed; generated `.app` resources, `.meomeosystem` payloads, AOSP
   outputs, Google packages, signing keys and machine-specific receipts remain
   local or operator-provided as described below.

## Current license decision

The repository has no root `LICENSE` file, so there is no repository-wide
license decision yet. That does not erase licenses already attached to
individual files: the audit currently finds explicit Apache-2.0 headers in
selected RootProbe, MeoMeoRoot, RootManager, PerformanceProbe, and graphics
probe sources, including the RootProbe and RootManager `MainActivity.java`
files, as well as an Apache-licensed AOSP protobuf. Those file-level terms
remain in force. Phosphor and Arcticons carry their own notices, which are
listed in [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md).

License coverage is incomplete across the tree. Files without an explicit
license or an applicable upstream notice remain subject to their authors'
copyright and have no implied permission to redistribute. Do not treat the
private repository as a blanket license, and do not add MIT, Apache-2.0, GPL,
or another license to unlicensed MeoMeoPlayer files by assumption.

Public release is therefore blocked until the owner explicitly chooses a
license for the original MeoMeoPlayer files, makes an explicit redistribution
decision for user-authored and other owner-controlled assets, and obtains the
exact upstream notices required by the source revisions used in a distributable
build. This document records those gates without choosing a license or
changing the private repository's visibility.

If the project later becomes public, the owner must choose a license for the
currently unlicensed original files, add its complete text at the repository
root, and review source headers, generated bindings, patches, artwork,
research copies, and build inputs against that choice before changing
visibility.

## Source allowlist for the private repository

The following paths are source or review material suitable for a private
GitHub repository, subject to the notices and review gates below:

| Path | Staging decision | Review condition |
| --- | --- | --- |
| `Package.swift` | Include | macOS 27 target is intentional. |
| `Sources/` | Include source | Do not stage generated APKs or local build output under `Sources/OrbitApp/Resources/`. |
| `GuestOS/` | Include source overlays, policy, and patches | The AOSP checkout and generated system images remain external. |
| `GuestTools/` | Include source and licensed icon inputs | Preserve Arcticons attribution and license. |
| `NativeRuntime/` | Include source, headers, patches, and provenance contracts | Remove local build logs/receipts with absolute machine paths from a release staging area. |
| `RuntimeBridge/` | Include protocol/source/tests | Exclude `.runtime-venv`, embedded CPython, native extension binaries, and local tokens. |
| `Scripts/` | Include reproducible source scripts | Review scripts that accept operator paths, SSH identities, or external Google bundles; never commit those inputs. |
| `Tests/` | Include tests and small fixtures | Keep intentional secret-like test strings clearly synthetic; the scanner does not print their values. |
| `Documentation/` | Include design, build, and research notes | Remove machine-specific evidence paths from any public release; treat private operational docs as private. |
| `Documentation/PrivateRecovery/` and dated machine evidence | Private only | Preserve in the private engineering record; exclude or sanitize it in any future public staging set. |
| `architecture/` | Include contracts and generators | Rebuild generated reports locally when needed. |
| `Packaging/` | Include manifests, entitlements, icon sources, and notices | Keep user-authored icon sources under the owner's control; do not include signed guest payloads or private keys. |
| `.github/workflows/` | Include only reviewed workflows | The AOSP workflow requires a private self-hosted runner and external Google inputs. |
| `README.md`, `AGENTS.md` | Include project guidance | Update any machine-specific claims before public release. |
| `research/` | Include authored notes and scripts selectively | Do not stage downloaded APKs, native libraries, copied papers, screenshots, or derived proprietary app dumps without a separate rights review. |

The recommended first staging operation is an explicit allowlist of the paths
above, followed by exclusions for generated and external material. Do not use
`git add .` as the first staging operation in this workspace.

## Paths that must stay out of Git

These are generated, machine-specific, signed, or potentially proprietary:

- `.build/`, `build/`, `out/`, `output/`, `SwiftProductBuild/`, `.swiftpm/`,
  `.playwright-cli/`, `config-temp/`, all `*.log` files,
  `*-build-receipt.json`, `*-source-freeze.json`, `manifest.pif`,
  `workspace-state.json`, and root build locks;
- `RuntimeBridge/.runtime-venv/` and the standalone CPython tree under
  `RuntimeBridge/python/`;
- `Sources/OrbitApp/Resources/MeoMeoHome.apk` and
  `Sources/OrbitApp/Resources/MeoMeoRoot.apk`; regenerate them from source
  with the Android build scripts and the operator's approved signing inputs;
- AOSP checkouts and outputs, `.meomeosystem` packages, `userdata`, `system`,
  `vendor`, `product`, `super`, `boot`, `ramdisk`, or other guest image files;
- Google Play/GMS/GSF APKs, external Google bundle directories, Google signing
  keys, platform/release keys, keystores, private certificates, and tokens;
- all raw `research/mumu-inspection/` exports, including APKs, native
  libraries, extracted smali/text, JSON reports, screenshots, and other
  proprietary app data. Only an authored inspection script may be staged after
  a separate review;
- copied research-paper PDFs, extracted text, and screenshots;
- private Azure builder state, SSH private keys, known-hosts files, cloud
  credentials, account data, runtime gRPC tokens, and host-specific logs.

The root `.gitignore` encodes the repeatable filesystem exclusions that can be
made safely. It is a guardrail rather than a license review; run the audit
script and inspect the staged file list before committing.

## Automated audit

Run this from the repository root before staging or pushing:

```sh
python3 Scripts/audit-public-repo.py --root . --json --strict
```

The audit walks only source candidates, reports blocked artifact classes,
flags high-confidence secret patterns without printing matched values, and
records absolute machine-path warnings separately. It also emits
`credential_assignment_reviews` for password/token-like assignments that
need a human decision; those reviews are not silently treated as safe. A
clean result does not prove that every upstream asset is redistributable; it
only establishes that the filesystem is free of the classes the script can
detect.

The audit also excludes known local-build metadata such as `*.log` and
`*-build-receipt.json`. A passing audit therefore does not make tracked private
recovery or historical receipt files suitable for public staging; inspect the
explicit staged allowlist separately.

Review the result together with:

```sh
git status --short --ignored
git diff --cached --name-status
git check-ignore -v --no-index \
  Sources/OrbitApp/Resources/MeoMeoHome.apk \
  Sources/OrbitApp/Resources/MeoMeoRoot.apk \
  research/mumu-inspection/apk/example.apk
```

Do not print or paste a token, private key, gRPC discovery file, Azure output,
or signed Google bundle into a review message. The audit intentionally emits
only path, line, and rule identifiers for suspicious matches.

## Asset and upstream review gates

Before any public release, complete these gates:

1. Keep `Packaging/ThirdPartyNotices-Phosphor.txt` and the embedded Phosphor
   MIT license with the host assets.
2. Keep Arcticons `ATTRIBUTION.md` and `LICENSE` beside the glyphs and comply
   with CC BY-SA 4.0 for artwork and GPL-3.0 for upstream code covered by that
   license.
3. Obtain the exact AOSP/QEMU/gfxstream/ANGLE notices for the source revisions
   used by a distributable build. Patch provenance is not a replacement for
   upstream notices.
4. Record the provenance of
   `jeremy-bishop-rqWoB4LFgmc-unsplash.jpg`. The filename identifies the
   requested Unsplash photo as `https://unsplash.com/photos/rqWoB4LFgmc`, by
   Jeremy Bishop. Unsplash's official license permits free commercial and
   non-commercial use, including copying, modification, and distribution; it
   does not require attribution, although the recommended credit is
   “Photo by Jeremy Bishop on Unsplash.” Keep the exact source URL and any
   transformed asset relationship in the release record. The supplied source
   file audited here is a 3648×5472 JPEG with SHA-256
   `1d5afe1c57a9ccb75c59d6fa7dc5727c2cc8f0733a72735ffac9ea5d6518dad1`;
   record a new hash if the app asset is resized or cropped. Separately
   review any recognizable people, brands, or other third-party rights shown
   in the image. The license does not permit selling an unmodified image or
   compiling Unsplash images into a competing service.
5. Confirm that the user-authored `Player.icon` and `Device.icon` sources may
   be redistributed under the license selected for the original project.
6. Confirm that every included binary was built from reviewed source and does
   not embed external signed packages, credentials, or machine paths.

The user has authorized creation and source publication to the private
`iamducnhat/MeoMeoPlayer` repository. Before each push, review the staged
allowlist, audit result and third-party notices. Keep the repository private;
a future public release requires the licensing review described above.
