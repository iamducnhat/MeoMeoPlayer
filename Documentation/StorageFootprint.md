# Android storage footprint

The user requested **800 MB–1 GB for a newly booted Android device**, then
clarified that the Android operating system itself must be reduced. This is
a target, not an accepted measurement. Optimize the built guest payload as
well as writable instance storage; sharing or sparse allocation alone does not
satisfy that request. Report the system image, host engine and instance data
separately so a smaller download is not confused with a smaller installed OS.
Virtual disk capacity is also separate from host allocation.

## Current baseline

A read-only inventory of the current QA AOSP package on 5 November 2026 found
about 4.76 GB of logical files. Its largest files are a 3.23 GB `system.img`,
a 576.7 MB initial `userdata.img`, a 111.1 MB `vendor.img`, and a 747.3 MB
engine directory. These are decimal units. This inventory describes the
shared package, not the marginal storage of a fresh instance.

A first-boot QA run on 5 November recorded 3,363,213,312 bytes of
per-instance allocated blocks after shutdown with Quick Boot enabled. Of
that, `snapshots/default_boot/ram.bin` accounted for 2,473,099,264 bytes and
`textures.bin` for 74,379,264 bytes. The remaining allocation was about
815.7 MB. This breakdown is diagnostic, not a verified fresh cold-boot result
with the new default; a second run must measure that configuration directly.
It does not establish unique APFS extent ownership.

New configurations disable Quick Boot by default. Existing profiles keep
their saved preference, and users can enable snapshots for faster startup.
The normal `AndroidRuntime.stop` path passed source cold-restart and cloning
persistence checks in AOSP QA run `9de2768e-73fd-4a77-987c-a4b0c2913efb`,
without an acceptance-test-side flush. This qualifies the default's tested
startup/shutdown path; the compact image still has its own runtime gate.

The configuration declares a 512 MB removable SD card, but the measured ARM64
API 36 runs did not create `sdcard.img`. Do not count that virtual capacity as
allocated storage. Android's internal emulated shared storage is separate.

The engine enforces a minimum data partition for modern Android, and its
first-boot free-space preflight currently follows that engine policy. Setting
a 1 GB virtual capacity is not the way to meet the host footprint target.
Do not remove only the host preflight while leaving the engine requirement
unchanged.

## Measurement

A fresh-instance run should record these boundaries separately:

1. Shared system and engine package.
2. Instance metadata before boot.
3. Writable userdata and auxiliary files after first boot and graceful stop.
4. Quick Boot snapshots, if enabled.
5. The same instance after a second boot, and an independent clone.

Record apparent file lengths and allocated blocks. On APFS, cloned files
share extents: `st_blocks`, `du` and summed file allocations do not establish
unique physical bytes or net SSD savings. Retain the copy strategy and, where
useful, a before/after volume-availability observation with its concurrency
limitations. Do not report compressed download size as installed storage.

## Engineering options

Keep system images shared and read-only. Use independent writable layers and
sparse allocation; retain copy-on-write cloning where supported. Measure
first-boot cache generation, the optional removable SD image and snapshots.
Any compaction must run with the instance stopped and preserve the filesystem,
encryption and backing-chain contracts. Core Android services, Play Store,
root and application compatibility remain required acceptance checks for the
corresponding local image. AOSP-only results do not prove Google-image size.

Sources: [Apple: reducing app disk usage](https://developer.apple.com/documentation/xcode/reducing-your-app-s-disk-usage),
[QEMU disk images](https://www.qemu.org/docs/master/system/images), and
[QEMU image utility](https://www.qemu.org/docs/master/tools/qemu-img.html).

## Compact Android build, 6 November 2026

The second AOSP-only candidate was built from source inventory
`13ab8fb432192c0a98f50da4bab5ba8826bbfa09b35c5107080234d7b4fce08d`
in run `347d8aaa-fd2c-412d-bde1-58daf8e555e2`. A fresh installed tree removed
stale files from previously installed optional apps. The Linux distribution
audit passed and all 71 downloaded export files matched the frozen manifest.
This is build and export evidence; runtime acceptance is recorded separately.

| Image boundary | Baseline | Compact candidate |
| --- | ---: | ---: |
| Four read-only raw partitions: system, product, system_ext, vendor | 1,591,672,832 B | 1,012,319,232 B |
| Additional system_dlkm raw image | Not measured at this boundary | 8,114,176 B |
| Emulator composite system image | 3,232,759,808 B | 1,085,276,160 B |
| Initial userdata seed, logical length | 576,716,800 B | 576,716,800 B |

The four-partition reduction is 579,353,600 bytes, about 36.4%. It combines
EROFS compression, optional-app removal and reduced Java debug information;
there is no isolated measurement attributing the gain to each change.
The five compact raw partition images total 1,020,433,408 bytes (973.161 MiB).
The composite includes its partition container and reserved capacity, so its
length differs from the raw partition sum.

The compact installed-files inventory still has substantial functional payload:
WebView is 207,953,424 bytes, Settings 81,941,633 and ThemePicker 49,239,596.
These APK lengths provide a useful next-audit boundary; they are not removable
savings. WebView supports the browser and embedded web content, while Settings
and ThemePicker retain system configuration, wallpaper and dynamic-color flows.
The remaining EmergencyInfo, Dialer, Messaging and print-service candidate
closures total 40,380,834 logical installed bytes before packing. Each removal
would need its own capability and compatibility checks. DeviceDiagnostics and
Traceur are already removed, so their earlier audit estimates cannot be counted
again. Locale/resource pruning has no measured build result yet.

The factory userdata seed remains sparse in Linux: 200,704 allocated bytes
for its 576,716,800-byte logical length. A plain transfer materialized those
holes on the Mac. The export workflow therefore preserves sparse allocation
and verifies that the seed's bytes still match the build hash. This is storage
representation of a factory seed, not deletion or compaction of user data.

The validated Mac package `compact-aosp-20261106-gpu0046` has 334 regular
files totaling 2,557,685,205 logical bytes, compared with 4,755,534,259 in the
baseline package. Summed file allocation is 1,989,128,192 bytes; APFS sharing
means this is not a unique-extent or net-SSD measurement. The unchanged host
engine accounts for 747,318,443 logical bytes. Android image/boot files account
for 1,771,415,255 logical bytes and 1,202,176,000 allocated bytes after preserving
the factory seed's holes. These totals exclude writable instance data.

The Linux build, AOSP-only audit, sparse-copy hash verification and full
managed-package validation passed. The exact compact AOSP package then
cold-booted at 2 CPUs / 2048 MB / 1280×720 / DPI 240 with Quick Boot off.
EROFS mounts and ANGLE Metal were observed. A normal-UID canary received an
Allow once root grant and executed as UID 0; Browser loaded web content and
the Files picker opened. These are actual guest checks, not source-only claims.

The exact AOSP package passed a separate distribution smoke: 900 seconds,
180 health samples, UID 0, ANGLE Metal, exit status 0 and normal removal of its
owned runtime. No new ANR was observed in the seven monitored core packages.
The test exercised Browser, navigation, rotation, Quick Settings and five
DPI/font cases. Its automated shade and geometry probes are bounded checks;
they are not whole-OS visual acceptance.

Two actual UI limitations remain. Notification permission and posting passed,
but NotificationManager contained the fixture while the tested shade routes
opened full Quick Settings and no card was observed. Separately, actual
1280×720 / DPI 640 / font 200% captures show Home dock/name collisions, oversized
Root content and Quick Settings overlaps. Keep these failures separate from
the service and automated-probe results.

The compact AOSP guest subsequently retained an owned Downloads marker, a
unique Global setting and Browser APK identity across a changed boot ID. Its
stopped AVD reported 922,087,424 allocated bytes (879.37 MiB) and 972,992,337
logical bytes. The child used for this check predated the new shutdown receipt
barrier. Its Start waiter lost the expected lifecycle UUID and timed out;
independent session, process and changed-boot readback established the restart,
but exact Start-intent correlation remains unverified. An earlier font-scale
marker failed because startup intentionally reapplied the profile value; that
failed receipt is retained rather than treated as lost userdata.

The separate private Google guest retained its owned APK, Downloads marker
and Global setting across cold restart. Both Stops used the current product
IPC handler and returned verified graceful-shutdown receipts. Its stopped AVD
reported 1,536,098,304 allocated bytes and 1,593,749,046 logical bytes. Store
returned to its unauthenticated landing after root and after cold restart.
These per-instance measurements exclude the shared OS and engine; summed
`st_blocks` does not measure unique APFS ownership or a whole 1 GB device.

## Stopped-device clone measurement

The independent V27 AOSP clone acceptance run
`9de2768e-73fd-4a77-987c-a4b0c2913efb` measured 709,570,560 allocated bytes
immediately after copying and 733,376,512 after clone boot, guest writes and a
verified runtime Stop. Logical lengths were 709,533,247 and 785,088,789 bytes.
Quick Boot was disabled. This is a real cold-booted clone, but it uses the V27
baseline guest rather than the new compact image, and excludes the shared
system package. The measurements use filesystem-reported `st_blocks`; they do
not measure unique APFS extents. Fresh compact-image allocation is recorded
separately after its own runtime checks.

The separate local Google package was built and verified from the same compact
product configuration. Its image/boot group is 2,308,286,167 logical bytes and
1,739,046,912 summed allocated bytes, including a sparse factory seed. Its
unchanged host engine is the same 747,318,443 bytes. Google payload adds real
size: the AOSP payload's 973 MiB figure must not be presented as the size of the
Google-enabled image. This package remains outside Git and release assets.

A read-only inventory of the pre-upgrade private Google package
`gpu0046-empty-invalidation-20261029` found 4,784,273,630 logical bytes across
326 regular files. The new local compact package has 3,094,485,858 logical
bytes across 333 files, about 35.3% less. These are whole shared-package file
lengths, including the unchanged host engine and the factory seed; they exclude
per-instance userdata. The old package is retained as an installer-created
rollback sibling after the protected upgrade recorded below. Google account
migration and net unique SSD allocation were not measured.

The exact private Google package also passed a separate native lifecycle run:
900.218 seconds of Home/Settings workload, root UID 0, ANGLE Metal, frame
progress, no new monitored ANR and verified normal shutdown. This does not
establish account migration, Play Integrity or sustained game performance.

## Installed app and private prerelease

Build `2026110602`, from clean host revision `f7b359c`, is installed in
`/Applications/MeoMeoPlayer.app`. Its bundled AOSP system matches the compact
package byte for byte; signature and self-contained RuntimeBridge validation
passed. Host app installation and the subsequent local Google image upgrade
are separate operations.

[Version 0.1.0-alpha.4](https://github.com/iamducnhat/MeoMeoPlayer/releases/tag/v0.1.0-alpha.4)
is a private prerelease containing one macOS app + AOSP DMG, source companions,
checksums and validation metadata. The DMG is 1,129,653,760 bytes, SHA-256
`e9b3b5d67d830b59cafa8c61fdb1b30feff67293cb8f73ab1b78647c03fed8eb`.
All ten release asset digests matched the local files. The primary DMG was
also streamed back from GitHub and matched in full, without keeping a second
download. The original project code is MIT licensed and free; upstream
components retain their licenses. Google APKs, local Google images and
userdata are excluded from the release.

The 900-second / 180-sample mounted-DMG smoke used host candidate `0bb1f54`.
The final host adds bounded property queries; it passed a rebuilt 942-test
Swift suite with 46 explicit skips and no failures. Its three public ADB
status APIs were also exercised on an actual private Android guest. Final
mount, signature, RuntimeBridge and full embedded-package comparison checks
passed. The 900-second runtime test was not repeated on the final host, and
these checks do not close the recorded notification or extreme-DPI defects.

A separate protected upgrade clone booted the compact Google image while
preserving the source. All three Google packages retained the same 19 active
APK paths, versions, hashes and verified base signatures. Source data and its
full stopped backup remained intact.

The canonical local Google package was then installed with a newly accepted,
candidate-bound `explicit_mixed_input_v1` review and adopted through the staged
upgrade transaction. Its isolated input run observed 11 guest touch devices,
REL_WHEEL, actual player tap/drag/scroll callbacks and a clean Mac-A key that
produced KEYCODE_A down/up, a TextWatcher event and exact private-file content
`a`. The key check passed again after cold restart; both stops were verified.
This keyboard qualification excludes the separately failed bulk-text tests:
ASCII stream text, unary text and clipboard Ctrl-V did not change the probe's
field. Those failures remain open in the work queue.

Post-adoption verification on the canonical instance observed a new Android
16/API 36 boot, all five EROFS mounts, ANGLE Metal on M3 Pro, actual ADB UID 0
and the enabled managed root broker. All three Google packages retained the
same 19 active APK paths, versions and hashes. Previously verified base
signatures were reused only after those exact byte comparisons. The temporary
ADB root probe returned to the source shell UID 2000 before a verified graceful
stop with exit status 0. The catalog, version cache and installed image/input
binding passed their final checks. The old package, rollback instance and full
stopped backups remain available. This verifies the bounded upgrade and boot;
Google account login, game data behavior and Play Integrity remain untested.

The retained QA report has an aggregate-count metadata error: it looked up
`apk_paths` while its verified per-package records use `active_apk_paths`.
The original report is unchanged, with a separate SHA-bound correction showing
7 Store + 11 Play services + 1 GSF APKs. All 19 path/hash assertions executed.
Earlier QA process-capture and privilege-probe failures were also preserved.
