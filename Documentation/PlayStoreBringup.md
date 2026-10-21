# Play Store bring-up: static compatibility result

This note records a read-only comparison between the official Play Store APK
extracted from the installed SDK Play Store image and the rootable API 36
`google_apis` image. It does not claim that Store login, licensing, Play
Protect certification, or Play Integrity works at runtime.

The reproducible audit is [inspect-play-store-compatibility.py](../Scripts/inspect-play-store-compatibility.py). Its machine-readable result is
[play-store-compatibility.json](../output/native/play-store-compatibility.json).
It validates GPT and liblp metadata, then reads only the selected ext4 files
at their logical partition offsets. It does not copy the rootable image's
multi-gigabyte `product` partition, start an emulator, invoke adb, install a
package, or modify an SDK image.

## Sources

The rootable source is:

```text
~/Library/Android/sdk/system-images/android-36/google_apis/arm64-v8a/system.img
```

The full Store APK was extracted earlier from the official SDK Play Store
source:

```text
~/Library/Android/sdk/system-images/android-36.1/google_apis_playstore/arm64-v8a/system.img
product/priv-app/Phonesky/Phonesky.apk
```

The extraction produced a 95,765,138-byte APK with SHA-256
`7d56a8073d704427e80b7655f22feaa619c34a7d14b8d9e79b08d2bda8301983`.
`aapt2` reports package `com.android.vending`, versionCode `84793030`,
versionName `47.9.30-31 [0] [PR] 805004130`. `apksigner` verifies its v3
signature and Source Stamp.

## What is present in the rootable image

The rootable image has ext4 logical partitions. The audit reads these files
directly from the `super` extent mapping:

| Component | Image path | Package | Version | APK signer SHA-256 |
| --- | --- | --- | --- | --- |
| Store stub | `product/app/LicenseChecker/LicenseChecker.apk` | `com.android.vending` | `1.8` / `1801` | `1975b2f17177bc89a5dff31f9e64a6cae281a53dc1d1d59b1d147fe1c82afa00` |
| GMS Core | `product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk` | `com.google.android.gms` | `25.26.35` / `252635035` | `8fd4a0e7b8eb7c726d2dac79445b2c7931f62b7eb692f5044bdcfdfaad070a36` |
| Google Services Framework | `system_ext/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk` | `com.google.android.gsf` | `16` / `36` | `d22cc500299fb22873a01a010de1c82fbe4d061119b94814dd301dab50cb7678` |

All three extracted APKs pass the local `apksigner` v3 verification. GMS and
GSF declare `com.google.uid.shared`; the Store APK and the LicenseChecker stub
do not declare that shared UID in their manifests.

The signer values in the table are the package signer from `Signer #1` in
`apksigner verify --verbose --print-certs`. They are not the optional APK
Source Stamp signer. The Phonesky artifact has a Source Stamp, but that stamp
does not replace the package signer used for package update checks.

The full Phonesky manifest contains 137 declared permissions. The stub
contains 7. The full artifact declares system/privileged capabilities such as
`INSTALL_PACKAGES`, `DELETE_PACKAGES`, `READ_PRIVILEGED_PHONE_STATE`,
`GRANT_RUNTIME_PERMISSIONS`, `REVOKE_RUNTIME_PERMISSIONS`, `DUMP`, and
`STATUS_BAR`. A manifest declaration does not grant a permission; the package
must also be installed in a trusted privileged location with the matching
system permission allowlists.

## v3 signing lineage check

The audit also runs the SDK's installed `apksigner.jar` through
`ApkVerifier.Result.getSigningCertificateLineage()`. This matters because a
different active leaf certificate can still be accepted when the new APK
contains a valid v3 proof-of-rotation from the old certificate.

The observed lineage records are:

| APK | v3 lineage | Lineage certificates in order | Shared-UID capability evidence |
| --- | --- | --- | --- |
| Phonesky | absent | none | not applicable |
| LicenseChecker | absent | none | not applicable |
| GMS | present | `1975b2f1…`, `d22cc500…`, `8fd4a0e7…` | all three entries report `hasSharedUid=true` |
| GSF | present | `1975b2f1…`, `d22cc500…` | the first entry reports `false`; the current `d22cc500…` entry reports `true` |

The full digests and the raw capability records are in the
`signing_lineage_audit` and `comparison` sections of the JSON report. The
apksig pair helper reports GMS-versus-GSF compatibility as directional:
`false` for `(GMS, GSF)` and `true` for `(GSF, GMS)`. A shared-UID decision is
not made by comparing leaf digests alone. Android's package-manager path checks
the shared-UID capability in both directions and checks that the lineages have
a common ancestor. The local artifacts provide the common ancestor and the
GMS lineage contains the GSF current signer with the shared-UID capability, but
this static check is not a substitute for a runtime package-manager result.

The relevant Android package-manager implementation is the official
`canJoinSharedUserId` path in
[PackageManagerServiceUtils.java](https://android.googlesource.com/platform/frameworks/base/+/master/services/core/java/com/android/server/pm/PackageManagerServiceUtils.java#651),
which checks `SHARED_USER_ID` capabilities in both directions and rejects a
divergent lineage. The ordinary update path separately requires the installed
data capability or a permitted rollback relationship; that check is in the
same file's package-update block at
[lines 557–603](https://android.googlesource.com/platform/frameworks/base/+/master/services/core/java/com/android/server/pm/PackageManagerServiceUtils.java#557).

## Compatibility conclusion

The stub and full Store use the same package name, `com.android.vending`, but
their signer certificates differ:

```text
stub     1975b2f17177bc89a5dff31f9e64a6cae281a53dc1d1d59b1d147fe1c82afa00
Phonesky f0fd6c5b410f25cb25c3b53346c8972fae30f8ee7411df910480ad6b2d60db83
```

Therefore a normal user-space replacement/update of the preloaded
`LicenseChecker` package is statically incompatible by Android's signature
matching rules **and has no v3 proof-of-rotation relationship**: both APKs
have no signing lineage, the active signer differs, and the stub signer is not
present in the full Store's lineage. This is the stronger conclusion after
checking lineage, rather than an inference from leaf certificates alone. The
Android package-manager contract would therefore reject a normal user-space
update on these artifacts; no install attempt was made, so the exact runtime
error was not collected.

The evidence points to a rebuilt or otherwise prepared privileged system image
as the path for a full preloaded Store. That image work would need to preserve
the matching Google package set, privileged permission allowlists, shared
signatures, filesystem metadata, and verified boot policy. The static audit
does not establish that simply transplanting Phonesky into the rootable image
would boot or make the guest certified.

Static GMS/GSF presence is useful prerequisite evidence only. It does not
prove account sign-in, Play licensing, Play Protect certification, a valid
device-integrity verdict, or Liên Quân acceptance. Those are runtime and
service-side results and remain unverified.

The small `ext4` reader used by the audit is kept outside the source tree at
`~/Library/Developer/MeoMeoPlayer/StoreBringup/python`; no Python dependency
was installed globally. Temporary APK extraction files, if retained for
inspection, are kept under that same external StoreBringup directory rather
than inside the repository.
