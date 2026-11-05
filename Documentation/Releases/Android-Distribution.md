# Android distribution boundary

MeoMeoPlayer keeps the installed operator-provided Google image separate from
the Android artifacts selected for private GitHub releases. Publishing a new
artifact does not install it on the operator's Mac or migrate an existing
device's userdata.

## Package modes

| Mode | Guest provenance | Installation boundary |
| --- | --- | --- |
| Operator-provided Google image | `PREBAKED_IN_GUEST` and a Google bundle SHA-256 | Preserve the existing local verification contract. Do not include this package in release assets. |
| AOSP-only distribution | `EXCLUDED_FROM_BUILD`, `AOSP_ONLY`, null Google bundle hash, and a hash-bound distribution audit | Admit only when the explicit audit and its guest-image bindings pass verification. |
| Historical engineering export | `NOT_PROVIDED` | Remains excluded from ordinary installation. Absence of a Google input alone is not a release record. |

The AOSP-only audit describes the build and its inspected contents. It is not
a signature from an external authority, a licensing grant, a Play Integrity
verdict, or evidence that a third-party service will accept the device.
Never relabel a Google-containing package by changing provenance fields.

## Release contents

The binary asset must be an immutable, verified system package created from
the selected Google-free build. Include its manifest and checksums, matching
build/source inventories, notices from the actual upstream revisions, and
the corresponding source required by included copyleft components. Preserve
their licenses and the project's modifications/build recipes. Source links
and patch hashes are useful provenance, but are not a substitute for source
delivery where the applicable license requires it.

AOSP contains components under different licenses; Android's own
[license guidance](https://source.android.com/docs/setup/contribute/licenses)
distinguishes the primarily Apache-licensed platform from components such as
the GPLv2 Linux kernel. For downloaded GPLv2 binaries, the
[GPLv2 text](https://www.gnu.org/licenses/old-licenses/gpl-2.0.html)
describes equivalent source access from the same designated place. Evaluate
the actual included components rather than applying a single license label
to the entire Android image.

Exclude operator-provided Google APKs and images containing them, existing
AVDs/userdata/snapshots, accounts, ADB authentication material, private signing
keys, cloud credentials, and proprietary inspection captures. A factory-empty
userdata seed produced by the selected AOSP build is distinct from a running
instance's userdata; its origin and empty state must be checked explicitly.

The repository remains private. Original MeoMeoPlayer code is licensed under
[MIT](../../LICENSE); the Android image and its third-party components retain
their own licenses. The owner's publication authorization does not change
upstream terms or the public-readiness gates in
[`OpenSource.md`](../OpenSource.md).

## Acceptance and recovery

Verify the final archive contents and hashes before upload, then verify the
uploaded assets against those hashes. Keep the checksum and assembly
instructions alongside split assets if an archive exceeds the host's
per-asset size limit.

Run the opt-in `AOSPDistributionSmokeTests` against the exact package with
`MEOMEO_AOSP_SMOKE_PACKAGE` and a new absolute `MEOMEO_AOSP_SMOKE_REPORT`.
The test uses a fresh UUID, disposable userdata and a private ADB server. It
requests Host GPU, observes the Metal renderer, checks root execution and
Google core-package absence, captures Home/Quick Settings/browser/Recents,
and records its owned process's shutdown result. Inspect the captured images;
successful commands alone do not establish visual acceptance. Retain failures
and skipped checks as failures and skipped checks in the release record.

Do not replace the canonical local Google package to exercise the release.
Preserve its image manifest, active instance, input evidence and at least one
known rollback when removing obsolete QA packages. Record the exact cleanup
targets and compare protected hashes before and after. Measure actual free
space rather than adding the apparent sizes of APFS clones.
