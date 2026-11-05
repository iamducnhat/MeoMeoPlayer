# Android guest footprint audit — 2026-11-05

This is a source-backed inventory of the Android 16 V27 guest. It records what can be removed safely and separates installed-file payload from actual disk/package size. It does not claim the 800 MB–1 GB target has been reached.

## Current result — 6 November 2026

The implemented compact product removes six additional optional modules:
EasterEgg, PhotoTable, DeviceAsWebcam, LiveWallpapersPicker, DeviceDiagnostics
and Traceur. Their matched installed closure is 31,188,410 bytes before
packing. Perfetto, traced and atrace remain available; Traceur is the removed
user interface. The existing eight-package runtime policy is unchanged.

The second clean-installed build passed the AOSP distribution audit. The four
raw read-only images fell from 1,591,672,832 to 1,012,319,232 bytes (36.4%).
Including system_dlkm, the compact raw image total is 1,020,433,408 bytes,
973.161 MiB. This compares raw image bytes with raw image bytes; the older
1,550,820,670-byte installed-file inventory below is a different boundary.
The emulator composite is 1,085,276,160 bytes. These figures exclude the host
engine and writable instance data, and do not establish a whole installed
Google-enabled device under 1 GB.

Both AOSP-only and private Google compact packages booted with EROFS and
ANGLE Metal on the Mac. Cross-UID root consent passed with Allow once. In the
private Google session the canary obtained UID 0 and Play Store subsequently
returned to its unauthenticated landing page in the same boot. No account
login or game performance is claimed. See [StorageFootprint.md](StorageFootprint.md)
for package boundaries and the remaining acceptance gates.

The sections below retain the initial inventory and the candidate decisions
that preceded this result. Earlier keep/remove proposals are not the final
product policy; the checked-in makefile and lightweight-policy.json record it.

## Baseline

The inventory is bound to the current AOSP-only QA composite by SHA-256 `29c5a0c03a8791f9089d4767dd00f92420d8cd552c251a1632c856f713657fcb`. Its `installed-files*.json` records total 1,550,820,670 bytes (1,478.98 MiB) across `system`, `product`, `system_ext`, `vendor`, and `system_dlkm`. This is installed payload, not the size of the sparse partition images, compressed release package, or fresh userdata. The bound image has no Google Play bundle; the local, private-GMS image is a separate artifact and needs its own inventory and measurement.

The current super group is 3 GiB, while the bound AOSP-only payload is about 1.45 GiB. The capacity reservation is not itself proof that the disk image consumes 3 GiB. Keep the 3 GiB cap during the first filesystem-format build; reduce it only after both AOSP-only and private-GMS outputs fit with measured headroom.

## Largest installed APKs

| Component | Baseline APK | Decision |
| --- | ---: | --- |
| Android WebView | 198.32 MiB | Keep. Apps use WebView for login, OAuth and embedded content; the product browser also uses it. |
| Settings | 78.15 MiB | Keep. Core device configuration and accessibility. |
| ThemePicker | 46.96 MiB | Keep. The guest uses Android dynamic colors and wallpaper/theme settings. |
| SystemUI | 37.85 MiB | Keep. Status bar, notifications, quick settings, permissions affordances and system dialogs. |
| framework-res | 35.42 MiB | Keep. Framework resources, styles, configuration and system UI dependencies. |
| LatinIME | 18.50 MiB | Keep. Text entry and accessibility input support. |
| Launcher3QuickStep | 16.51 MiB | Keep pending a tested replacement. It provides the current Quickstep/Recents integration; removing it would need a real Recents implementation first. |
| DeviceDiagnostics | 14.19 MiB | Keep in this candidate. Its exact impact on host GPU diagnostics and support has not been disproved. |
| EmergencyInfo | 11.80 MiB | Keep. Safety and accessibility-related system surface. |
| StorageManager | 11.00 MiB | Keep. Storage management/settings integration. |
| DocumentsUI | 7.41 MiB | Keep. File picking, APK/document access and system contracts. |
| Traceur | 5.25 MiB | Keep. System tracing is useful for diagnosing GPU, frame pacing and performance regressions. |

The figures above come from matched V27 `installed-files*.json`, not estimates from screenshots. Several of the largest entries are Android platform functions that the emulator depends on; hiding their icons would not reduce their footprint.

## Implemented build-only reductions

The matched inventory confirms these optional modules and exact installed paths. The product removes them from the gaming image while leaving the existing eight-package runtime `disable-user` profile unchanged:

| Module | Matched installed payload | Removed capability |
| --- | ---: | --- |
| EasterEgg | 2,404,703 B | Android Easter Egg activity |
| PhotoTable | 545,508 B | Demo photo screensaver; static wallpaper picker remains |
| DeviceAsWebcam | 3,135,724 B | Android-as-webcam mode; the host has no guest USB/UVC gadget forwarding |
| LiveWallpapersPicker | 4,437,172 B | Stock live-wallpaper picker and its feature declaration; static WallpaperPicker2 and WallpaperCropper remain |
| **Total** | **10,523,107 B / 10.035 MiB** | Sum of matched installed-file records only |

The total is not the eventual disk-space saving: shared files, filesystem metadata, compression and image packing can change the result. Build module overrides are separate from runtime package disabling and are reversible by rebuilding the full product configuration.

## Filesystem candidate and measurement gate

The goldfish board supports `EMULATOR_RO_PARTITION_FS=erofs`; the matched `fstab.ranchu` already carries ext4/EROFS mount alternatives for `system`, `system_ext`, `product`, and `vendor`. The candidate selects EROFS for those four read-only images and keeps AOSP defaults (`lz4hc,9`, 16 KiB pcluster). `system_dlkm` is already EROFS. The builder must verify final BoardConfig values, image metadata, and successful mounts; a source flag alone is not proof that the output changed.

EROFS is a measured candidate, not a promised size or speed improvement. Compare the old and new per-partition image bytes, the composite package bytes, cold boot, idle RSS/PSS, UI interaction and a repeatable Liên Quân session. Also confirm root consent-on/off, ADB, Play Store/WebView, input, notifications, file picking and Recents after boot. Retain Host GPU and do not fall back to software rendering to obtain a smaller image.

AOSP's Android 16 r4 defaults document `PRODUCT_ART_TARGET_INCLUDE_DEBUG_BUILD=false` and `PRODUCT_MINIMIZE_JAVA_DEBUG_INFO=true`. The matched V27 inventory already uses release ART, so pinning it is not an additional saving. Minimizing Java local-variable/type tables is a separate candidate; stack traces remain, while JDWP exposes less local information. Measure its actual artifact delta.

## Why 800 MB–1 GB is not established

The additional optional application removals identified here sum to about 10 MiB before image packing. Most of the measured baseline consists of WebView, Settings, ThemePicker, SystemUI, framework resources, keyboard, and the Quickstep implementation. Reaching 800 MB–1 GB while retaining Google Play, root in the same profile, WebView/browser, normal Android UI, accessibility and Recents requires a much larger verified reduction than this app trim provides. EROFS and image packaging may reduce bytes on disk, but their result has not yet been built or measured. The target should be evaluated using the delivered compressed package and a freshly created instance's actually allocated storage, reported as separate numbers.

Useful next audits are locale/resource pruning (after preserving English and Vietnamese and testing Google/app flows), and replacing Launcher3QuickStep only after the product owns and validates the same Recents behavior. Do not remove SystemUI, framework services, storage/file/permission providers, WebView, ART, accessibility or telephony identity components based only on package size.

## References

- [AOSP Android 16 r4 Go product defaults](https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/target/product/go_defaults_common.mk) — ART debug and Java debug-info flags.
- [AOSP Android 16 r4 ART product selection](https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/target/product/runtime_libart.mk) — release/debug ART APEX selection.
- [AOSP EROFS documentation](https://source.android.com/docs/core/architecture/kernel/erofs) — EROFS support and configuration.

## Candidate 2 — optional handset, diagnostics and print surfaces

This read-only audit supersedes the unsupported keep rationales in the earlier app table for DeviceDiagnostics and EmergencyInfo. It does not change the frozen source staged for build `a276ef6d-0de5-46e8-b14f-25a8f620971f`. All byte counts below are matched installed-file records for composite SHA-256 `29c5a0c03a8791f9089d4767dd00f92420d8cd552c251a1632c856f713657fcb`; they are payload counts, not promises about packed EROFS bytes, boot time, or RAM.

| Current component and exact installed closure | Source role and candidate tradeoff |
| --- | --- |
| DeviceDiagnostics — 15,071,459 B / 14.373 MiB (APK + ODEX + VDEX) | Android 16 r4's own README describes a refurb-project placeholder linked from Settings > System > Reset options. Its manifest contains screen and touch tests, camera/QR evaluation, attestation, battery/storage activities and trade-in providers. Its module depends on `DeviceDiagnosticsLib`, whose Java dependencies are statically packaged; module-info has no separate runtime `required` module for this app. The source and installed module closure do not identify a GPU/render backend dependency. Remove from the normal gaming image to save about 14.37 MiB; retain in a QA image if its screen/touch/device-evaluation flows are needed. This is a QA-app decision, not a claim that the app has zero diagnostic value. |
| Traceur — 5,593,844 B / 5.335 MiB (APK + ODEX + VDEX) | This is the Android system-tracing UI: its manifest registers the Settings page, Quick Settings tiles, trace services and a document provider. It is distinct from the tracing backend. The same image separately contains named Perfetto/traced/atrace files totaling 4,174,797 B / 3.981 MiB. Traceur can be excluded from a gaming profile if host tooling provides an adequate trace-capture path; keep `perfetto`, `traced`, `traced_perf`, `traced_probes`, `atrace`, their init/config files and related libraries. Removing the app loses the guest trace UI, QS tile and guest-side trace sharing; it does not justify removing the backend. |
| Dialer — 12,101,291 B / 11.541 MiB, including its 1,517 B privileged-permission XML | This is the dialer/call-log/voicemail user interface, installed by AOSP's telephony product list. Its direct closure is the APK and compiled files plus `privapp_whitelist_com.android.dialer`; static Java dependencies are embedded in the APK, and `org.apache.http.legacy` is a shared framework library used elsewhere. Removing it means no normal Dialer UI or default call-intent handler unless another app supplies one. Keep `Telecom`, `TeleService`, `TelephonyProvider`, `MmsService`, `ContactsProvider` and emergency-call routes independently. Consider removal only in a gaming profile with this UI loss accepted and resolver/call behavior verified. |
| Messaging — 11,292,579 B / 10.770 MiB including its two required native libraries | This is the SMS/MMS UI and declares launcher, `APP_MESSAGING`, `VIEW`, `SENDTO` and share-intent entry points. Its exact direct installed closure is the app's 11,138,843 B plus `libframesequence` (35,232 B) and `libgiftranscode` (118,504 B); module-info lists those two as required only by `messaging`. Removing it loses the stock Messages UI and its intent handlers, while the separate `MmsService` and `TelephonyProvider` can remain. Verify the default-SMS role state and intent resolution if removed. |
| EmergencyInfo — 12,532,981 B / 11.952 MiB including its 1,352 B privileged-permission XML | This app owns the emergency/medical information settings and view/edit activities, emergency-assistance intent, emergency-dialer trampoline and emergency gesture action/provider. Its Java libraries and gesture components are statically included in the APK, not separate installed APKs. Removing it deletes those guest emergency-info/gesture affordances; keep `Telecom` and `TeleService` emergency call handling. The manifest does not establish that this is an accessibility service, so the earlier accessibility label was too broad. Keep by default unless the emulator profile explicitly gives up these emergency-information surfaces and the resulting behavior is tested. |
| PrintSpooler + BuiltInPrintService + PrintRecommendationService — 4,453,983 B / 4.247 MiB including their installed JNI/CUPS/WFDS libraries | `PrintSpooler` implements the system `BIND_PRINT_SPOOLER_SERVICE` and `PRINT_DIALOG` path; BuiltInPrintService supplies the built-in print service, PDF rendering and printer-add UI; PrintRecommendationService supplies recommendations. Removing this entire closure disables the guest print dialog/spooler and built-in printer discovery. It is an explicit product-capability tradeoff, not a harmless hidden-app removal. If printing and PDF output matter, retain it; if they do not, remove the whole stack together and test that Settings and apps fail gracefully. |

The combined ceiling for removing all five app groups above is 61,046,137 B / 58.218 MiB of matched installed payload before filesystem packing. A less aggressive proposal that keeps emergency information and printing but removes diagnostics, Traceur, Dialer and Messages is 48,513,156 B / 46.266 MiB before packing. These are not runtime-memory savings and are only about 3.9% of the 1,478.98 MiB baseline even in the aggressive case. Preserve the phone/framework modules rather than using these UI removals as a reason to remove `Telecom`, `TeleService`, `TelephonyProvider`, `MmsService`, `ContactsProvider`, core providers or accessibility services.

One separate, measurable compile-size candidate is the TeleService speed-compiled ODEX: the matched image contains 7,255,416 B / 6.919 MiB of `TeleService.odex` within a 16.390 MiB TeleService closure. The current MeoMeo product explicitly requests speed dexpreopt for TeleService because its services start during boot. Do not remove that request based only on size; compare a build without it for cold boot, phone/emergency intent startup and sustained guest behavior before accepting the tradeoff. This is disk payload only and does not by itself imply reduced guest RAM.

### SDK/test output is not the installed OS footprint

The matched `module-info.json` contains 72,104 build modules, including 18,255 paths under `testcases`, 25,563 under `nativetest*`, and 13,500 under output `data` paths. These counts are build-output references, not counts of files installed into the guest. The five matched `installed-files*.json` inventories cover only `system`, `system_ext`, `product`, `vendor` and `system_dlkm` (3,839 file paths total); they do not enumerate userdata. The current export allowlist deliberately selects one GPU QA binary from those outputs, `data/nativetest64/librenderengine_test/librenderengine_test` (6,515,384 B / 6.214 MiB), while excluding the broad testcases/fuzzer/benchmark trees. Keep that binary in the private QA export if it is still used for GPU validation; omit it from a user-facing image export only after preserving a QA copy. The Android package's `userdata.img` remains a distinct seed and storage measure, not part of these installed-file sums.

## Candidate 2 source references

- [DeviceDiagnostics README, Android 16 r4](https://android.googlesource.com/platform/packages/apps/DeviceDiagnostics/+/refs/tags/android-16.0.0_r4/README), [manifest](https://android.googlesource.com/platform/packages/apps/DeviceDiagnostics/+/refs/tags/android-16.0.0_r4/app/src/main/AndroidManifest.xml), [app build definition](https://android.googlesource.com/platform/packages/apps/DeviceDiagnostics/+/refs/tags/android-16.0.0_r4/app/src/main/Android.bp), [library build definition](https://android.googlesource.com/platform/packages/apps/DeviceDiagnostics/+/refs/tags/android-16.0.0_r4/DeviceDiagnosticsLib/src/main/Android.bp).
- [Traceur manifest](https://android.googlesource.com/platform/packages/apps/Traceur/+/refs/tags/android-16.0.0_r4/AndroidManifest.xml), [Traceur build definition](https://android.googlesource.com/platform/packages/apps/Traceur/+/refs/tags/android-16.0.0_r4/Android.bp), [Perfetto Android tracing documentation](https://perfetto.dev/docs/quickstart/android-tracing).
- [EmergencyInfo manifest](https://android.googlesource.com/platform/packages/apps/EmergencyInfo/+/refs/tags/android-16.0.0_r4/AndroidManifest.xml), [build definition](https://android.googlesource.com/platform/packages/apps/EmergencyInfo/+/refs/tags/android-16.0.0_r4/Android.bp), [Telecom manifest](https://android.googlesource.com/platform/packages/services/Telecomm/+/refs/tags/android-16.0.0_r4/AndroidManifest.xml), [TeleService manifest](https://android.googlesource.com/platform/packages/services/Telephony/+/refs/tags/android-16.0.0_r4/AndroidManifest.xml).
- [Dialer manifest](https://android.googlesource.com/platform/packages/apps/Dialer/+/refs/tags/android-16.0.0_r4/AndroidManifest.xml), [Dialer build definition](https://android.googlesource.com/platform/packages/apps/Dialer/+/refs/tags/android-16.0.0_r4/Android.bp), [Messaging manifest](https://android.googlesource.com/platform/packages/apps/Messaging/+/refs/tags/android-16.0.0_r4/AndroidManifest.xml), [Messaging build definition](https://android.googlesource.com/platform/packages/apps/Messaging/+/refs/tags/android-16.0.0_r4/Android.bp), [AOSP telephony app package list](https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/target/product/telephony_product.mk), [AOSP product package list](https://android.googlesource.com/platform/build/+/refs/tags/android-16.0.0_r4/target/product/aosp_product.mk).
- [PrintSpooler manifest](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-16.0.0_r4/packages/PrintSpooler/AndroidManifest.xml), [PrintSpooler build definition](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-16.0.0_r4/packages/PrintSpooler/Android.bp), [BuiltInPrintService manifest](https://android.googlesource.com/platform/packages/services/BuiltInPrintService/+/refs/tags/android-16.0.0_r4/AndroidManifest.xml), [build definition](https://android.googlesource.com/platform/packages/services/BuiltInPrintService/+/refs/tags/android-16.0.0_r4/Android.bp).
- [MeoMeo export allowlist](../Scripts/finalize-android-guest-export.py) — the exact test/data selection boundary described above.
