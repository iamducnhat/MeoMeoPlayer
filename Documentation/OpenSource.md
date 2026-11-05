# Source, license and distribution

MeoMeoPlayer is free of charge. The original project source code owned by
Nguyen Duc Nhat is licensed under MIT; the complete terms and scope are in the
root [`LICENSE`](../LICENSE). The GitHub repository is private, so the source
is not publicly accessible. This document describes the source boundaries for
maintainers and contributors. It does not change repository visibility.

MIT applies only to original MeoMeoPlayer code. It does not replace a license
or grant permission for material with its own notice. In particular, it does
not cover third-party source, artwork, trademarks, Google packages, Android
images, signing material, or user data. See
[`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md) for the known component
and asset terms. A binary distribution also needs the notices and permissions
required by every component it contains.

## Material with separate terms

- Source files marked `Apache-2.0` keep that license. The renderer bridge
  `NativeRuntime/AndroidEngine/src/backend_renderer_state.cpp` carries
  `GPL-2.0-only` and remains under those terms.
- Phosphor icons are MIT licensed. Their notices and source records stay with
  the assets.
- Legacy Arcticons artwork is CC BY-SA 4.0. Upstream code remains GPL-3.0
  where that license applies. Preserve the attribution and license files.
- The `Player.icon` and `Device.icon` Icon Composer files are owner-controlled
  artwork. The root MIT grant does not cover them. Their owner has not granted
  a separate license for redistribution in this source package.
- The default wallpaper derives from Jeremy Bishop's Unsplash photo. Its
  Unsplash license and source URL are recorded in the third-party notices.
  The source grant does not settle separate rights for any recognizable
  people, brands, or other works in the image.
- Google Play Store, Google Play services and Google Services Framework are
  operator-provided components. They are excluded from the repository and
  the AOSP-only source package. Do not redistribute them without permission.

The source tree contains selected AOSP-derived patches, interfaces and test
fixtures. A build that contains AOSP, QEMU, gfxstream, ANGLE or other upstream
components must ship the exact notices required by the source revisions used
for that build. Patch records and this file do not replace those notices.

## Source and build boundary

The repository contains project source, patches, build recipes, tests and
provenance contracts. Generated applications, APKs, Android system images,
userdata, local checkouts, Google bundles, signing keys and machine-specific
build records are separate inputs or outputs. Their presence in a local build
does not bring them under the root MIT license.

The AOSP-only image can be built from the documented source and operator
inputs. A Google-enabled image must stay outside source exports and releases
unless the operator has distribution rights. See the
[Android distribution guide](Releases/Android-Distribution.md) for the image
boundary.

## Preparing a clean source export

Private and historical engineering records remain in or alongside this private
repository and should not enter a source export. The tracked audit omits the
work backlog, dated QA and build receipts, raw MuMu inspection data, copied
papers, local build outputs, and machine-specific logs. Review the complete
path list and file contents before any visibility change. Do not export Git
history as publicly reviewed history: it may retain files removed from the
current tree.

Use the tracked-file audit to inspect working-tree contents at paths listed by
Git while leaving the original repository untouched:

```sh
python3 Scripts/audit-public-repo.py --root . --tracked-only --json \
  > /tmp/meomeoplayer-public-source-audit.json
```

The report lists excluded private paths, machine-path warnings, suspicious
credential assignments and blocked files. `tracked-only` means the path list
comes from `git ls-files -z`; file contents are read from the current working
tree. The audit is a preparation aid. It always reports that public release
readiness still requires human review, and it does not establish license
compatibility, ownership, source reproducibility or rights to distribute a
binary. The default audit mode has a different scope and must not be described
as a public-release review.

Keep the repository private until the exported path set, file-level licenses,
asset permissions, upstream notices and any distribution artifacts have been
reviewed. MIT licensing and free use of the product do not change GitHub
visibility or grant rights to excluded material.
