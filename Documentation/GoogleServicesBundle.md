# Matched Google services input for the MeoMeoPlayer guest

`Scripts/prepare-google-services-bundle.py` prepares a local input directory
for the Linux AOSP guest build. It takes the Store, GMS Core and Google
Services Framework APKs from one installed Android SDK Google Play image and
records the image hash, APK hashes, signer certificates, v3 verification and
the GMS/GSF signing-lineage audit.

The current source image is:

```text
~/Library/Android/sdk/system-images/android-36.1/google_apis_playstore/arm64-v8a/system.img
```

The default external bundle is:

```text
~/Library/Developer/MeoMeoPlayer/GoogleServicesBringup/google-services-bundle-api36.1-arm64
```

The bundle is an operator-local directory. The repository and the macOS app
do not contain these Google APKs or signing keys. The AOSP build script can be
given this directory on a Linux build host through
`MEOMEOPLAYER_GMS_BUNDLE` or `--gms-bundle`; its existing validator then checks
the exact `bundle.json` contract and stages presigned APKs into the guest
product.

## Signing-lineage tools from a clean AOSP tree

The pinned AOSP tag is `android-16.0.0_r4`. Its upstream
[`tools/apksig/etc/apksigner` launcher](https://android.googlesource.com/platform/tools/apksig/+/refs/tags/android-16.0.0_r4/etc/apksigner)
checks a JAR beside the launcher, then `lib/apksigner.jar`, then the Android
tree's `../framework/apksigner.jar`. Therefore a clean Linux host build is
expected to produce:

```text
out/host/linux-x86/bin/apksigner
out/host/linux-x86/framework/apksigner.jar
```

The validator follows that finite order. The build wrapper passes the AOSP
paths explicitly so it cannot accidentally pair an AOSP `apksigner` launcher
with an unrelated SDK JAR:

```bash
Scripts/validate-meomeo-gms-bundle.py \
  "$MEOMEOPLAYER_GMS_BUNDLE" /tmp/meomeo-gms-staging \
  --aapt2 "$AOSP_ROOT/out/host/linux-x86/bin/aapt2" \
  --apksigner "$AOSP_ROOT/out/host/linux-x86/bin/apksigner" \
  --apksigner-jar "$AOSP_ROOT/out/host/linux-x86/framework/apksigner.jar" \
  --java "$(command -v java)" \
  --javac "$(command -v javac)" \
  --lineage-source Scripts/inspect-apk-lineage.java
```

`--apksigner-jar` is a path-selection option only. The validator still runs
the supplied `apksigner` launcher for each APK's signer, v3 and certificate
checks, then compiles and runs the lineage verifier against the supplied JAR.
If the JAR is absent, mismatched, or cannot compile/run the verifier, the
bundle remains unverified. The upstream module definition is in the pinned
[`tools/apksig/Android.bp`](https://android.googlesource.com/platform/tools/apksig/+/refs/tags/android-16.0.0_r4/Android.bp).

The preparation command reuses materialized files under
`~/Library/Developer/MeoMeoPlayer/GoogleServicesBringup/playstore-extraction`
when they are available. If extraction is needed, pass the locally built
EROFS reader:

```bash
Scripts/prepare-google-services-bundle.py \
  --dump-erofs /path/to/dump.erofs
```

The reader maps the GPT/liblp `product` and `system_ext` logical partitions
read-only and extracts only the three package paths plus the explicit Google
permission/sysconfig files. It does not copy or modify an SDK image.

The bundle contains `Phonesky.apk`, `GmsCore.apk`, `Gsf.apk`, `bundle.json`,
`source-provenance.json`, and the selected XML files under `image/`. The
contract keeps the original APK bytes and requires package IDs, SHA-256
hashes, active signer certificates and v3 verification. GMS Core and GSF
must also expose the signing lineage/shared-UID evidence required by the
guest validator. The report's `source_kind=directory` and `source_sha256` use
the same canonical tree digest as `Scripts/validate-meomeo-gms-bundle.py`.

The report also contains two static audits. The bounded `aapt2 dump badging`
audit found no required `uses-library` or split-APK declaration for the three
base packages. GMS Core advertises an `armeabi-v7a` fallback in addition to
`arm64-v8a`; the presence of the native arm64 code means this bundle audit does
not require a 32-bit guest. GSF declares `android.hardware.wifi` and
`android.hardware.faketouch` as required features; the guest feature set must
provide those baseline capabilities.

The validator now filters and stages the fixed XML inputs into its generated
GMS folder. It preserves every valid permission name for the exact Store, GMS
Core and GSF package entries, including the non-framework names
`com.android.permission.USE_INSTALLER_V2`,
`com.google.android.settings.setup.dock.RUN_DOCK_SETUP`, and
`com.android.voicemail.permission.READ_VOICEMAIL`. Unrelated Google package
privileges are excluded. The split-permission, GSF hidden-API, Store staged
installer, GMS/Store runtime, and Google build-feature files are parsed and
filtered to the fixed core-role rules. XML DTD/entity markup, namespaces,
symlinked sources, unsafe paths, unknown tags, and invalid permission names are
rejected.

The generated folder also contains `gms-copy-files.mk`. It defines the
MeoMeo-owned `MEOMEOPLAYER_GMS_COPY_FILES` variable and maps the filtered
files into product or system_ext `etc` locations with `meomeoplayer-*` target
names. The fixed MeoMeo product overlay must include this make fragment. The
validator's output is therefore a build input contract; static staging does
not prove that a Linux guest was built or that Google login, licensing, Play
certification, Play Integrity, or game-server access succeeds.

`READY_FOR_LINUX_VALIDATOR` means only that these static local checks passed.
It does not mean that the guest has booted, that Google account sign-in or
licensing works, that Play Protect has certified the device, or that any Play
Integrity verdict or Liên Quân login has succeeded. A metadata timeout or
missing APK-signing tool is recorded as `NOT_METADATA_VERIFIED` and cannot be
used as a successful guest input.
