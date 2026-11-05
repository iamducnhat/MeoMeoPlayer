# MeoMeoPlayer work queue

This queue records requested work. A queued item is not implemented or verified.

## Compact Android and instance management — 6 November 2026

The current work is tracked in [StorageFootprint.md](StorageFootprint.md),
[AndroidLightweightAudit-20261105.md](AndroidLightweightAudit-20261105.md),
[InstanceManagement.md](InstanceManagement.md), and
[HostLibraryDesign.md](HostLibraryDesign.md). The records below this section
are historical checkpoints.

- The compact AOSP and separate private Google builds completed on Azure.
  Both immutable exports were downloaded and hash-verified. The AOSP-only
  distribution audit passed. The Google image remains local and is excluded
  from release inputs. The owned builder was deallocated after transfer.
- Four raw read-only partitions fell from 1,591,672,832 to 1,012,319,232 bytes.
  The compact five-partition payload totals 973.161 MiB. Shared engine,
  partition-container overhead, factory userdata and per-instance data remain
  separate accounting boundaries.
- The compact AOSP image cold-booted on the Mac with 2 CPUs, 2048 MB RAM,
  1280×720 at DPI 240, Quick Boot off, and ANGLE Metal on Apple M3 Pro.
  The system-as-root mapping and vendor/product/system_ext mounts are EROFS.
  Cross-UID Allow once root consent, Browser web content and Files passed.
  A separate exact-package AOSP smoke completed 900 seconds / 180 samples,
  exit 0, UID 0, ANGLE Metal and no new target ANR. It passed five automated
  DPI/font probes; actual 1280×720 at DPI 640/font 200% still has Home, Root and
  QS visual failures. Notification permission/posting passed but no visible
  notification card was observed through the tested shade routes. These
  remain open UI defects. Compact AOSP cold-restart markers survived, but
  the older QA child lost exact Start-intent correlation; its retained timeout
  is not a clean current-handler acceptance. Stopped AVD allocation was
  922,087,424 bytes, excluding shared system/engine and unique-extent claims.
- The local compact Google package passed cross-UID root and a subsequent
  Store unauthenticated landing in the same boot/session. Its separate
  native lifecycle check passed 900.218 seconds of Home/Settings workload,
  UID 0, ANGLE Metal, frame progress, no new target ANR and normal shutdown.
  A separate actual product-handler cold restart retained its owned APK,
  Downloads marker and Global setting; both Stops had verified durability
  receipts. Stopped AVD allocation was 1,536,098,304 bytes, excluding shared
  system/engine and unique-extent claims. Play Integrity and account login
  remain untested. Canonical adoption has its own bounded verification below.
- Notification follow-up: at the normal 1280×720 / DPI 240 profile, the QS
  dump reports min=max=height=672, outer shade fully expanded, `mQsExpanded`
  true but QS fraction zero. The finite-QS zero-range promotion is a concrete
  source/runtime lead for the notification route failure; it is not yet a
  demonstrated fix or proof that the card is only occluded. Preserve these
  dumps before changing the height/expansion contract.
- Actual stopped-device cloning passed run
  `9de2768e-73fd-4a77-987c-a4b0c2913efb` in 143.161 seconds, including copied
  test APK, Settings and marker data, independent clone writes and source
  preservation. All four stops used the runtime's bounded durability barrier,
  with no test-side flush. The headless test does not prove visible GPU
  presentation or account/session compatibility for all apps.
- New profiles disable Quick Boot; existing saved preferences are retained.
  Verified shutdown receipts and the engine's persistent `version_num.cache`
  prevent unsafe clone publication and accidental writable-overlay resets.
- The Sketch-based native SwiftUI library has actual normal, search-empty,
  rename-empty and narrow-window captures. A real grid keyboard-focus defect
  was fixed with SwiftUI editing focus and retested successfully: pointer
  selection, arrows, Shift range, Command-A and Space toggle. Native toolbar
  search and overflow were observed at the minimum-width tiled window.
- Boot/root polling now requests its named properties; runtime observation
  filters a fixed whitelist in the guest before transfer. Missing versus empty
  fallback behavior and the public full-table limit remain unchanged. The
  focused 28-test suite passed, including real shell filtering of an oversized
  fixture and error propagation. A sampled real table was only 23,072 bytes,
  so this is bounded-query work, not a confirmed cause/fix for an earlier QA
  output-limit failure. A rebuilt full Swift suite subsequently passed 942
  tests with 46 explicit skips and no failures; the bounded host UI policy
  check passed for 37 host Swift files.
- Clean host `f7b359c` / build `2026110602` is installed in `/Applications`.
  Private prerelease `v0.1.0-alpha.4` is published with one app + AOSP DMG,
  source companions, checksums and validation. All ten asset digests matched;
  the primary DMG was also streamed back from GitHub and matched in full.
  Google images/APKs and userdata remain local. Five exact QA/staging roots
  were retired after handle/mount checks; logs, source and backups were kept.
- The protected source-data upgrade clone passed against the exact compact
  Google package, with all 19 active Google APKs unchanged and source hashes
  preserved. A fresh candidate-bound mixed-input review was accepted after
  actual tap/drag/wheel callbacks and clean Mac-A-to-`a` readback passed before
  and after cold restart. The compact Google image is now installed and the
  canonical upgrade transaction is committed. Its post-adoption boot verified
  Android 16, five EROFS mounts, ANGLE Metal, ADB UID 0, enabled root broker and
  all 19 unchanged active Google APKs. ADB returned to source UID 2000 before
  verified graceful stop/exit 0. Catalog/cache hashes and current image/input
  binding passed. The installer-created old package, rollback instance and
  full stopped backups are retained. Account and game-session behavior were
  not tested. The QA report's incorrect aggregate count has a separate
  SHA-bound correction derived from its verified per-package records.
- Compact Google input QA observed actual tap, drag, wheel and numeric
  keyboard callbacks. Bulk text remains a separate open defect: short-ASCII
  stream text and authenticated unary text (default and explicit keypress)
  returned without changing the focused probe's text. The Unicode clipboard
  route delivered Ctrl-V key events but no text change. Preserve these failed
  readbacks; a keyboard-topology qualification does not establish bulk-text
  or clipboard acceptance. No comparison establishes whether this predates
  the compact image.
- Five additional stopped, failed input-QA stores were retired after exact
  process/open-handle checks; 116 safe evidence files were copied and
  hash-verified first. Their totals were 4,520,719,760 logical bytes and
  4,241,305,600 summed allocated bytes. These are file-level measurements,
  without a unique-APFS-extent claim. Newer QA and canonical data were kept.
- Original project code uses MIT, MeoMeoPlayer is free, and the repository stays
  private. Five README languages were reviewed with Humanizer. Public source
  export and full VoiceOver/Full Keyboard Access acceptance are not claimed.

## MuMu gap implementation — historical status, 31 October 2026

The owner requested implementation against the existing MuMu reverse-engineering
reports. The current per-gap source and runtime status is recorded in
[MuMu-Gap-Closure.md](MuMu-Gap-Closure.md). This section retains the October checkpoint;
the current compact-image work is recorded above.

Latest checkpoint (31 October, 20:08 UTC / 1 November locally): storage
cleanup is complete. The last reread after retiring the stopped disposable
native failure runtime observed about 30.5 GB free. Its ANR, logcat, DropBox,
emulator logs and session/configuration metadata were retained and checked;
production data, the private Google image, source, signing keys and personal
files were preserved. Azure builder `meomeo-aosp32` is deallocated with its
source disk retained. SonataHost was not changed.

AOSP V27-retry3 build `c284b057-c1cf-4983-b372-7e7a8b93f18f` succeeded from
`afcb8a1`. The metadata export, 61-row delta clone, required-clone AOSP-only
package and GPU0046 composition were verified. Raw manifest `b832d5f1…` and
final manifest `d2e79be2…` bind the actual frozen guest, Host3118 harness and
`f91fcd87…` GPU backend. The managed packaging suite ran 317 cases with one
explicit skip and no failures. Source was pushed to the private repository;
no Google payload was uploaded.

The V27 full-OS run passed the five DPI/font cases (120, 320, 640, base-density
font scale 2, and DPI 640/font scale 2), followed by 900 seconds / 180 health
samples with no target ANR. Root UID 0, ANGLE Metal, Browser launch and native
navigation were observed. At DPI 120, actual 2/3/4-task Recents dumps and
screenshots show centered groups: x=800, zero center error and no card
clipping. At DPI 640/font scale 2, Home's terminal Browser row fits wholly
above the dock and a tap on the reacquired tile opens Browser. Root's list
scrolls. These are bounded runtime results, not whole-OS visual acceptance.

Two actual visual defects remain: notification-shelf icons overlap the QS
active-app footer at DPI 640/font scale 1, and some Recents snapshot content
has a wallpaper strip/crop after density changes. A freshly created opaque
Browser task removes the large split but retains a narrow left strip; its
snapshot cache records 1600×900, density 120 and nontranslucent content. The
raw snapshot versus thumbnail-child seam still needs discrimination. Do not
change the accepted group-balance formula to hide either defect.

The separate V27 native IOSurface run failed its cold-boot gate after 49.47
seconds with a Phone `SIM_STATE_CHANGED` ANR, before its 900-second workload.
This is a retained failure, not native-pipeline acceptance or a demonstrated
GPU crash. No ANR waiver, Phone disablement or software fallback was used.
The Phone main-thread dump is in UICC subscriber-ID lookup during
`TelecomAccountRegistry.setupAccounts`; it is not a GL stack. Unlike the saved
V26 Binder wait, the V27 instant is Java/UICC/Telecom work. A synchronized
system_server stack and Binder transaction capture are still missing, so the
underlying ten-second stall is not causally resolved.
The runtime stopped normally; its disposable disk was retired after evidence
archival. See `Q/native-v27-retry3-full-os-20261101-3118`,
`Q/native-v27-retry3-display-bridge-20261101-3118`, and
`Q/cleanup-receipts/v27retry3-stopped-native-failure-20261101-retry1`.
Host3118 and the new guest remain QA-only; installed Host3116 and the private
Google image are unchanged. Physical controller/trackpad/IME, complete visual
acceptance, host live-resize acceptance and sustained game FPS remain open.

Earlier checkpoint (31 October, 18:37 UTC / 1 November locally): storage
cleanup is complete and about 32.3 GB was available after the last disposable
runtime was removed. Production guest data and the private Google image were
preserved. Host `2026103118` is built and staged, with 71 focused host tests
passing and 25 AOSP cases with one explicit runtime skip. It is not installed
over production Host3116. Actual empty-manager, search-focus, New Device sheet
and Model-menu captures are retained in `Q/host3118-visual-empty-20261101`.

V25's separate native IOSurface lifecycle test completed 900.106 seconds of
workload, 94 contexts/transitions and normal cleanup. It used Host GPU/ANGLE
Metal and reported no target ANR, transport failure or producer CPU pixel
readback. This is producer-to-DisplayBridge evidence; GPU blits and diagnostic
pixel probes remain, and no game-FPS, physical-240-Hz or fully zero-copy claim
is accepted. The receipt is in `Q/native-v25-display-bridge-20261101-3118`.

V26-retry1 AOSP build `a3e6e849-feba-4f5a-83a2-ca7dd608bc42` completed on
Azure. Its verified 61-row clone, no-Google package and GPU0046 composition
completed, producing final manifest `710a367d…`. The full-OS run in
`Q/native-v26-retry1-root-acceptance-20261101-3118` failed the DPI-640 Quick
Settings gate before the 900-second health phase. Root UID 0, ANGLE Metal,
browser/navigation and preceding DPI cases passed, but those do not accept the
image. The runtime was removed normally and production was not changed.

Live QS diagnostics found `mExpansionHeight=NaN` with both min/max equal to
772, logical expanded state true and physical fully-expanded state false.
Reducing QQS to one row did not resolve it. Source commits `ee12995` and
`0d29ec6` normalize nonfinite heights before persistent storage and preserve
strict V25/V26 predecessor migrations; 73 focused tests passed and an
independent source review found no material P1/P2 issue. The original upstream
NaN producer remains unproven, and the new source has no runtime acceptance.

Two subsequent cold diagnostics of the same V26 manifest failed the Phone
`SIM_STATE_CHANGED` boot ANR gate; a third passed boot plus 180 diagnostic
health seconds. All outcomes and normal runtime removals are retained. Phone
traces show synchronous telephony Binder work, but no matching system_server
stack establishes the server-side cause. No ANR waiver, Phone disablement or
GPU fallback was introduced.

That third diagnostic captured the actual Recents geometry with 2, 3 and 4
tasks at DPI 120, plus the DPI-320 phone layout. Every tablet balance guard
was true. The helper counted a phantom column by adding raw row translations
to one common task origin. Two cards therefore centered at x≈516 instead of
800; three cards clipped the left column. The page-normalized bounds require
offset -292.5 for two tasks and -8.5 for three/four, rather than the observed
-576.5 and zero. Source correction and fresh-image verification remain open.
See `Q/native-v26-recents-live-diagnostic-retry2-20261101-3118/manual-recents`.

The following checkpoints retain their original evidence and dates.

Earlier checkpoint (31 October, 16:27 UTC): host `2026103117` was built
from `df5e3ee` and statically verified without installation or a guest launch.
Its focused host suite ran 71 tests with zero failures. The separate AOSP
suite ran 24 cases with one explicit runtime skip and zero failures; the new
vertical Quick Settings target and gutter-selection tests ran successfully.
The receipts and staged harness are in `Q/host3117-build`. These are build and
pure-test results, not rendered guest acceptance.

AOSP V25 run `f6357442-eab6-4b76-ba8a-cea1908251b2` completed successfully
on Azure at 16:11:47 UTC from guest source `1eeb712`. Its first metadata
export failed because the audit parser treated the balance and diagnostics
stages of `RecentsView.java` as one path identity despite their distinct
source roles. Commit `f5b8247` keeps artifact inventories path keyed and
preserves typed source roles; conflicting hashes for the same identity still
fail. The full packaging suite passed 309 tests with one skip. A fresh
create-only export retry is in progress; no V25 runtime, visual, native
pipeline, or promotion result is recorded yet.

The owner's storage cleanup request is complete. Obsolete owned QA/build
payloads and rebuildable inactive caches were removed with inventories and
logs retained. A 16:14 UTC reread observed about 57.6 GB available. Production
Android data and the private Google image were preserved. APFS logical
file sizes are not reported as physical bytes reclaimed; the bounded final
cleanup's immediate observed free-space delta was 859,770,880 bytes. The
receipts are in `Q/cleanup-receipts/cleanup-status-20261031.json` and its
linked deletion manifests. Disk space is no longer the fresh-boot blocker.

The current installed host build is `2026103116` from commit
`3a113d28608daaf5807a18767f5678b3b736cd42`; its install receipt is
`Q/host3116-install-receipt.json` and its focused receipt at
`Q/host3116-build/host3116-focused-tests-receipt.json` records 71 tests passed
with zero failures; the successful logs record `[104/105] Applying
MeoMeoPlayer` and `[104/106] Emitting module EmulatorNativeTests`, and the
final build receipt status is passed. Host3115's
preceding V18 120-second run completed with
constant player/session identity and `measurements_completed=true`; its
verified correlation report records 4,581 positive `presentedTime` values
(53.30%) and 4,014 zero values (46.70%) out of 8,595, with positive
presentations about 38.2 callbacks per second under load and one paired
pause/unpause transition per timing record. This remains host diagnostic
evidence, not a physical refresh, game-FPS or performance-promotion result.
Earlier Host3108 macro normal/error/Tab-focus captures and Host3110/3111 input
and native diagnostics remain retained. The installed Host3112 opt-in
CAMetalDisplayLink diagnostic is rejected after an orientation-transform clear
failure and subsequent SIGSEGV. Continuous display-link mode remains opt-in
and default OFF; the Host3116 predeclared A/B was not completed (A1 was attempted and excluded after a pre-workload Home ANR), so no A/B
result or default promotion is accepted. The A1 run was excluded before
workload comparison after a pre-workload Home input-focus ANR; see
`Q/host3116-ab/A1/excluded-anr.json`, which records the 5-second
`FocusEvent(hasFocus=true)` timeout and no ANR waiver. IOSurface CPU-copy,
staging and error counters were zero; native transport remains opt-in and
MMAP remains the default.

The actual Host3113 V18 QA boot used epoch
`21132864-3545-4552-B4ED-CCC179539C97`, engine PID `75300` and player PID
`75274`; Home was visible through IOSurface. Initial Metal metrics recorded
zero CPU pixel-copy bytes, zero staging bytes and zero errors, with the display
link enabled at a 120 FPS preference and a 120 FPS screen maximum.
Cmd-H hid the instance with zero errors; reopening the child, using native
Home, and applying four native rotations returned to landscape with the same
player alive and zero Metal errors. The native Controls OFF → Save → open
editor → Down selected Tap → Tab → Done without profile modification probe
passed with `saved_key_mapping_enabled_after_done=false`. Host3113's two
120-second, 128-iteration asynchronous GPU workloads completed with constant
player/session identity and zero GL errors; guest
`draw_entry_hz_scheduled` rates were 231.875 Hz and 214.517 Hz, with
`performance_judgment=not_evaluated`. These are guest draw-entry measurements,
not host presentation or physical-FPS rates. This is not performance
acceptance or a physical 240 FPS result. Physical controller, trackpad pinch
and IME behavior remain untested.

The 3110 input probe delivered six real guest two-pointer MOVE samples with
stable guest IDs 0/1, finite coordinates, increasing separation and clean
pointer-up/up over the corrected 180 ms keyboard-pinch path. Plain ASCII and
exact Vietnamese/combining/Han/emoji paste passed. The P-bound action
intentionally moves guest focus; after refocus, the exact ASCII probe passed.
Physical trackpad pinch, physical controller acceptance and physical IME
composition remain unclaimed.

The V18 native IOSurface lifecycle diagnostic completed 900.036 seconds of
workload in 957.126 seconds, received 4,250 frames, recorded zero transport or
acknowledgement failures, and exited cleanly. It verifies producer to
DisplayBridge only. A separate host3108 GUI session observed
`actualUploadMode=iosurface`, native texture import/presentation, zero CPU
pixel-copy/upload bytes and zero staging bytes. Two 120-second asynchronous
samples produced guest onDraw rates of 221.975 and 208.275 Hz while the
paired Metal slice measured approximately 59.5 presented FPS and 57
unique-content FPS at a roughly 16.6667 ms interval. These measurements do
not establish physical 240 FPS or
the cause of the 60 Hz presentation cadence. The ordinary MMAP path remains
the default, and the rejected owned-frame no-copy experiment remains off.

V18's original system smoke passed root, ANGLE Metal, browser/navigation, all
density/font cases, 900 health seconds and clean removal, but its DPI 640/font
2 Home and Quick Settings captures remain visually rejected. The V19 AOSP
build, 59-row clone and package completed, but its runtime was rejected at the
DPI 640 Quick Settings gate. The private Google V19 build terminal succeeded,
but its product was not downloaded, packaged, or adopted; promotion remains
blocked. The V20 AOSP build failed in the precompile/patch-validation stage
because the legacy V19 migration metadata did not bind the recorded V18
predecessor. The V19 strict fix at `586` has 292 Packaging tests and 19 Quick
Settings tests passing, with one skip in each suite. V21 AOSP-only run
`5e7a8526-04a1-4f84-89ad-674f6d62bc3a` completed its Azure terminal with
remote result `PASSED` and no Google bundle. The subsequent local clone-delta
package passed with a 204-file `system.json` manifest (SHA-256
`6d7d20fcdc695e6ea54ea95c25fcf0cf2428e719549e171024406ad91a9c459c`). The
composition/f91-derived candidate then passed its native pipeline; the result
is SHA-256
`f4f5f04eb147d87c1db8e66033b4c2523e13782d7e9b4def52898d68cc9436b5`, and the
GPU0046 candidate manifest is SHA-256
`caf8f1497199351b616d802b7c6734c937db6d83343bc06aa899dd1953e5bbc0`.
The full-OS plan-only stage passed against the actual Host3113 harness. Fresh
V21 root acceptance was then rejected after 181.019 seconds at DPI 640 Quick
Settings: root UID 0, ANGLE Metal, browser/navigation, DPI 120/320 and the
zero ANR begin/end gate passed, owned-runtime cleanup exited 0, and 900-second
health was not reached. The tile measured raw 57 dp at `[64,464,784,692]`,
but the parent clip bottom 660 left 49 dp visible; the 72 dp natural-size
patch did not resolve the defect. Recents settled as two left-stacked cards
with x envelope 254..772 (center about 513 versus display center 800); see
`Q/native-v21-root-acceptance-20261031/recents-balance-defect-assessment.md`.
V21 promotion remains off/rejected. The latest V21 Quick Settings/font-scale
1.0 DPI 640 acceptance also failed; the Quick Settings fix remains pending.
Recents source candidate `b403b7f` is source-approved with 14 focused tests and
no runtime validation. V22 Quick Settings/Recents source work is in progress.
This is no longer a capacity-pending composition claim. The
V18/3111 native-19 held-lease diagnostic passed, but two
independent GUI launches on the final image remain a separate proof
requirement. Physical 240 Hz remains unclaimed.

The earlier negative results remain binding: V14's first cold boot failed the
Phone ANR gate; V15 failed Recents at DPI 640 and did not reach the combined
font-2/900-second gates; and the corrected f91 cold run failed the Phone ANR
gate before display acceptance. These failures are retained rather than
reinterpreted by the newer host diagnostics.

## AOSP-only release and project cleanup — 30 October 2026

The owner requested a no-GMS Android release while preserving the working
Google Play installation on the Mac. The explicit AOSP-only build/package
contract and loader audit are implemented; `NOT_PROVIDED` engineering exports
remain excluded. The audit binds the final image inventory and inspects APK
identities and factory userdata. See the
[distribution boundary](Releases/Android-Distribution.md).

The canonical GPU0046 Google package passed full file verification with the
new loader (manifest `37487348…`, engine `3f8ec754…`). The completed cleanup
retired 81 exact obsolete QA/staging/app/cache/export targets and measured
25,721,683,968 bytes reclaimed across the bounded passes. Compact evidence,
the active instance, canonical package, input proofs and GPU0045 rollback
were retained; apparent APFS clone sizes were not counted as reclaimed space.

The fresh Linux no-GMS build exposed pre-compiler integration errors: a
Quickstep Git-blob typo, the corresponding helper hash pin, a Python list-type
guard, and porcelain status parsing in the native stock-app patch helper.
Those were corrected with focused regression tests. Build
`88df80c7-1d55-4a1e-9fb7-1cbd8acc9867` subsequently completed Ninja 6523/6523.
Its audited v10 export was published with the private `v0.1.0-alpha.2`
prerelease, separate from the local Google installation. Fresh disposable
acceptance observed root, ANGLE Metal, browser/navigation, notifications,
Quick Settings, rotation and a 900-second health observation. Four bounded GPU
runs and the GLES invalidation probe passed their recorded gates.

That release's visual acceptance remains partial: Quick Settings clips at
1600×900, DPI 640 and font scale 2.0. The actual settled screenshots retain
this failure. The later MuMu-inspired repair work must use a fresh source
freeze/build and new screenshots; the alpha.2 result cannot establish the new
source's acceptance. The release and cleanup record is retained in the
separate private QA archive (SHA-256
`76c87feeccaf69c05439316e83b920e81fdf0b4cb4e751dd27626bcb935adb84`) and is
not part of this source checkout.

## GPU0046 Vinhomes Resident stall — 30 October 2026

Fixed the reproduced GLES translator empty-vector hardening trap in
`glInvalidateFramebuffer` and the related helper/sub-framebuffer path. The
corrected Host GPU / ANGLE Metal backend is installed with the existing guest
image and userdata preserved. A 1,200.44-second run, 41 health samples and four
planned cold-launch/context cycles passed. The normal manager-launched session
then reached Resident's login form, retained root UID 0 and Store rendering,
and passed pointer/wheel plus four-orientation smoke checks.

The exact source/build/package identities, rejected first build, API probe,
staged provenance mutation tests and remaining startup/authentication limits
are recorded in [GPU0046-Vinhomes-Resident-QA.md](GPU0046-Vinhomes-Resident-QA.md).
This repair does not close the transport, 240 FPS or broader UX items below.

## Source synchronization — 29 October 2026

The source checkpoint now includes the subsequent browser/adaptive guest UI,
manager/instance lifecycle, mixed pointer/touch input, synchronized rotation and
GPU0045 context-lock repair commits. See
[GPU0045-20261026-QA.md](GPU0045-20261026-QA.md) for the exact package and bounded
26 October runtime result. This synchronization is not a new runtime test or
a replacement for the earlier negative observations below.

The GPU0045 normal run used Host GPU / ANGLE Metal, root ADB UID 0, Store load
and host-wheel scroll, and four-orientation input checks. Ten 120-second GPU
workloads completed with zero guest GL and host Metal errors and no reproduced
signal 11. A context preemption/restore warning and cleanup diagnostics remain.
The normal transport remains MMAP, native IOSurface capability remains false,
and neither 240 FPS nor universal stability is accepted.

The [MuMu architecture review](MuMu-Architecture-Review.md) identifies the next
transport and input work. Outstanding items remain:

- Fresh current-backend-bound IOSurface producer/bridge and promotion proof; remove
  the normal screenshot/MMAP-to-Data-to-Metal pixel-copy boundary.
- Continuous resize cadence and input-to-present measurements; keep guest
  resolution/DPI stable during ordinary host-window resizing.
- Complete trackpad momentum, focus-loss cancellation, gamepad and control-map
  behavior through a unified input dispatcher, with runtime acceptance.
- Matched workload performance/RAM measurements, remaining high-DPI/system-app
  visual cases and release qualification.

Raw MuMu inspection artifacts, Android/Google images, userdata, private signing
material and local runtime receipts are not part of this source synchronization.
The publication target remains the existing private GitHub repository.

## Historical checkpoint: Host075 cold image, Host074 package, and Host072 bounded runtime — 25 October 2026

The current cold-image QA is Host075 under
`QA/host075-home0926-new0011-native-20261025/`. Its boot binding records
source commit `073f4b3d71095e39c92a78374d9916bdb726bf79`, composed manifest
SHA prefix `fe71c4b…`, Host074 backend SHA prefix `74528460…`, fresh userdata,
and no native frame override. The managed engine is PID 15986 in session
`51778F54-B2F6-4111-8D0A-527928F5ACDF`; the cold boot ID is
`dbef1ee4-d742-4faf-893d-359cc1e03a96`.

The first bounded 90-second cold-boot observation reached `sys.boot_completed=1` with
Home 0.9.26 (version code 2026102507), Root 0.5.13 (version code 2026102503),
and Google Play Store 47.9.30. The existing root shell reported UID 0 and the
ANR listing was empty at the observation time. This is a cold-boot and package
presence result, not a full new-release UI, lifecycle, or Store-account
acceptance.

The first owned cross-UID Root probe (`root-crossuid-run-r1`) remains a
negative result: it timed out without an answered consent result, recorded
denial 125, and cleaned up its owned state. The automatic consent popup was
nevertheless captured in the actual PNG/XML evidence. This failure is
preserved and is not replaced by the later retry.

The fresh Root R2 retry passed its bounded owned canary on the same Host075
boot. The actual MeoMeoRoot consent dialog was captured, the parent observed
and tapped `Allow once`, and the run completed with distinct requester UID
10153 and target UID 10152/PIDs, `su_uid=0`, `su_exit=0`, matching marker,
intact target, and clean cleanup. The recorded scope is the owned cross-UID
canary only; it does not establish arbitrary app, third-party, or game-memory
access and does not bypass consent policy.

The same-boot Store observation rendered the unauthenticated Google Play sign-in
screen at 1600 × 900 while the boot ID remained
`dbef1ee4-d742-4faf-893d-359cc1e03a96`. Root `Allow once` and Store launch
therefore coexist in this bounded cold boot. Account sign-in, downloads, Play
Integrity, and game compatibility remain unverified.

The source/build queue behind this image now includes committed changes
`073f4b3` (digital-pressure handling), `77735ed` (optional-null validator,
38 tests), `9908c5f` (hardened GPU43 builder/teardown, 3 tests), `37c9bb6`
(macro empty-list UI/native-list correction), and `f9363d4` (five-role
packager). The Azure new0011 plus Home 0.9.26 export completed its 263/263
build, downloaded 40/40 files, and matched all 40 remote/local hash-size
checks with receipt prefix `b990684…`. The composed Host073 manifest has SHA
prefix `fe71c4b…` and the Host074 backend has SHA prefix `74528460…`; the
strict package review covers 321 files.

Host074 v3 independently reviewed as PASS with manifest prefix `57857…`,
backend prefix `74528460…`, and receipt prefix `903e036…`; the review records
320 entries, all 9 compile checks, all 14 reuse checks, and all postimages
passing. The `f9363d4` packager repair then passed all 44 packager tests, and
the composed Host073 321-file package passed typed-parent verification. These
are completed source/build/package gates. Host073 runtime launch, promotion,
and full acceptance remain pending.

The last verified repository push remains HEAD `8d341f2` on the private remote;
its receipt is `QA/private-push-8d341f2-20261025/push-receipt.json`. No newer
push or public-release claim is recorded in this checkpoint.

Host072 is retained as a separate bounded runtime record for the earlier
Release GPU path. Its bootstrap exposed duplicate-open behavior and a bad
`Info.plist` codesign state. A manual stop during boot allowed a second launch
at PID 3996 without a recorded parent start; the trigger is unknown and three
lifecycle races remain under repair. The second stop at 13:26:37 UTC was
graceful with exit status 0. This candidate is not a Host073 promotion.

The Host072 digital-pressure probe passed mouse input and two mapped digital
contacts: repeated down/up/down/up actions delivered active pressure 1.0 to
the guest, re-registered the second contact, and did not use release pressure
as the release gate. The bounded macro probe also passed two digital taps plus
one wait at approximately `(400,315)` and `(1199,584)`, each with pressure
1.0. Its empty/invalid state still showed a clipped or missing sheet header;
the native-list fix from `37c9bb6` is not runtime accepted.

The Host072 Release GPU60 guest workload completed with 11,810 draw-entry
callbacks over 60 seconds and zero GL errors. In the active 48.771-second
post-warm-up interval, host presentation counted 5,312 callbacks
(108.916/s), 4,023 unique contents (82.487/s), and 4,096 received frames
(83.984/s); CPU pixel-copy bytes and staging bytes were zero, Metal errors were
zero, and the window was visible. Transport recorded 23 timeouts, no errors,
and approximately 12.8 ms p95 request latency. This was one run under ambient
load with no workload/noise equivalence to the earlier Debug run; it is not a
causal Release comparison, 240 FPS result, native19 result, or 900-second
acceptance.

The latest native19 result remains the earlier Host067 bounded transport
acceptance only. It has not been reproduced for the Host072/Host073 v2 or the
Host075 cold image. No 900-second lifecycle, physical 240 FPS, Host073
promotion, or new-release UI/accessibility acceptance is claimed here.

Cleanup Batch 1 is complete. The receipt is
`QA/qa-app-build-cleanup-20261025/batch-1-deletion-receipt.json`; it records
530,243,584 nominal bytes deleted and an actual free-space increase of
337,358,848 bytes within two seconds. Current PIDs 15778, 15927, 15986, and
62587 were alive throughout, and retained sibling hashes were unchanged.
Cleanup Batch 2 is also complete. It removed 14 old top-level app bundles
(excluding `firstAppBuild092052` and `firstAppBuild092052-final`) and 6 old
scratch entries; its receipt is
`QA/qa-app-build-cleanup-20261025/batch-2-deletion-receipt.json`. The batch
records 2,082,336,768 nominal bytes deleted and a 667,049,984-byte observed
free-space delta, with all four current PIDs alive and retained metadata
hashes unchanged. Across both batches, 17 app-build targets and 6 scratch
targets were removed: 2,612,580,352 nominal bytes and 1,004,408,832 bytes of
measured within-window free-space delta (about 957.9 MiB), subject to the APFS
ambient-space caveat. No QA userdata was removed; canonical data, source,
logs, and screenshots were retained. The bounded cleanup is now stopped. Its
summary records 14,095,200,256 bytes available (13.13 GiB) at 14:19:45 UTC;
free space can fluctuate with background activity, so that snapshot is not a
fixed current-capacity claim. The summary is
`QA/qa-app-build-cleanup-20261025/cleanup-summary.json`.

### Current queue gates

- Launch the completed, typed-parent-verified Host073 package and run its cold
  boot and runtime acceptance.
- Complete the lifecycle worker repair and reproduce a clean owned shutdown.
- Accept the macro empty/invalid state and remaining key-map/control surfaces.
- Validate the new Home/SystemUI release UI at runtime and high density.
- Test Store sign-in/download and Play Integrity separately from Store launch.
- Keep arbitrary third-party/game memory access explicitly unclaimed.
- Obtain a physical-present measurement before any 240 FPS claim.
- Run a fresh 900-second lifecycle observer with native Metal evidence.

## Previous checkpoint: Host067 native19, Host068/Host071 memory/GPU/UI follow-up, and active QA — 25 October 2026

The latest bounded native-window run is `native19-a`. The collector passed with
workload/native exits `0`, stable boot and process generations, a visible native
window, IOSurface transport, 22,472 presented frames in the captured host
snapshot, zero CPU pixel-copy bytes, and zero host Metal errors. The full lease
gate validated 19 distinct IOSurface marker frames. This accepts the bounded
native transport/visibility diagnostic only; its readback is diagnostic-only
and it is not an FPS measurement.

The guest workload ran for 120 seconds after a 10-second warm-up, requested 240
FPS, and observed a 1600 × 900 display mode at 240.00005 Hz. These are guest
request and display-mode observations, not physical scanout, gameplay FPS, or a
240 FPS acceptance.

The six-case native DPI stress passed five horizontal cases: 160 DPI/font 1.0,
240 DPI/font 1.3, 320 DPI/font 1.0, 480 DPI/font 1.5, and 640 DPI/font 2.0.
Each produced fresh Home/Root captures and a bounded GPU workload with no GL
errors. The sixth case used `wm size 900x1600` as a logical override and failed
after 769.964342875 seconds because the native presentation bridge rejected the
logical geometry and produced no new guest frame after the owned action. The
classification records physical 1600 × 900, logical 900 × 1600, continuing
native frames, zero host Metal errors, and successful recovery to physical
size/density/font with frame reception resumed. This is a geometry rejection,
not a GPU deadlock or a successful 900-second run; the earlier Host066
ANGLE/WMS hang remains separate.

A real physical rotation check succeeded: rotation 90 produced a snug
900 × 1600 portrait window with correct native presentation and no letterbox,
then restored the rotation policy to `free` and the physical 1600 × 900 / 320
DPI baseline. At 640 DPI/font 2.0, the Root main `ScrollView` also passed two
bounded up swipes and two return swipes with semantic changes and restored top;
this does not accept every Root details dialog or the volume panel.

The Home idle diagnostic remains active. A visually static Home increased its
frame count by 189 in about three seconds and UIAutomator exited without XML;
Root foreground made control capture work. This is guest redraw/accessibility
idle activity, not evidence of a native producer repost alone, and its cause is
unresolved. It is not attributed to Root permission or classified as a GPU
deadlock.

A newer five-second foreground comparison held Root at frame count 635 to 635
while Home advanced from 49,004 to 49,308. This confirms a landscape idle
redraw loop in the Home comparison; it does not identify the underlying cause
or attribute the loop to Root.

The native Controls Editor has a bounded interaction result on the same boot.
Supported-tools and empty-focus states were captured, a center placement was
added, physical key `K` was recorded, and Done saved the editor state. A fresh
owned TouchReceiptProbe r2 run received a focused single tap at
`799.9512,449.97266`, within the expected `800,450` point, with matching
down/up receipts. Drag/drop, multi-contact, hold, continuous scroll, focus-loss
cancellation, rotation input, and macro playback remain unaccepted; the first
probe start reused an existing activity and the fresh r2 run is the accepted
receipt.

The exact-2-GiB QA hook is in source commit `c90b8fe`. The matched Host068
candidate build completed with build-receipt prefix `1c416f56…`, and its runtime
comparison is now partially observed. The DEBUG-only hook adds
`-lowram` only for the exact authorized instance UUID in
`MEOMEOPLAYER_QA_EXACT_MEMORY_DEVICE_ID`; it does not change Host GPU behavior
or add a production setting. No memory reduction claim is accepted from the
current boot and diagnostic measurements; the host-RAM and performance
comparison remains unaccepted.

Host068 booted both memory configurations. The exact-memory guest reported
`MemTotal: 2017768 kB`, heap `512m`, and an empty low-RAM property; the default
guest reported `MemTotal: 2527692 kB`, heap `576m`, and the same empty low-RAM
property. The exact-memory GPU60 workload recorded 12,661 measured
draw-entry callbacks over 60 seconds with zero GL errors; its draw-completion
count was 12,660. The profile tools were intrusive. These are guest and
diagnostic observations; they do not establish a host-RAM or performance
benefit, and no causal benefit claim is made.

On the default boot, the initial GPU60 workload recorded 3,428 measured draws
over 60 seconds (about 57.1 per second), and the `probe4dd-reapply30` run
recorded 1,778 over 30 seconds (about 59.3 per second). The actual SystemUI
startup ANR dialog was above the probe in both observations; the state is
preserved in `QA/host067-gpu43-native-20261025/captures/host068-default-gpu60.jpeg`.
After an actual wait removed that dialog, `probe4dd-after-dialog30` recorded
7,010 draws over 30 seconds (233.667 per second), Android Display API 240 Hz,
and zero GL errors. These are bounded draw/callback measurements, not physical
present or FPS results. The earlier 60-Hz runs remain dialog-confounded and
are not RAM-comparison evidence.

The early-retry probe posted and executed once without exhausting its retry
budget. This is a bounded callback-fix observation, not evidence of the FPS
root cause. The successful and failed Host068 runs are both preserved.

Home QA reproduced an actual `globalLayout` plus grid-padding/parameter feedback:
the reported values were `220/218` in portrait and `786/786` after returning to
landscape. The blur path recorded only three draws and one inset event in this
diagnostic, so this does not by itself attribute the loop to blur. The first
padding-only fix then failed r1: landscape `globalLayout` and padding reached
`806/806`, while the gfx count rose from `175` to `588`. The actual cause was
stale global-layout listeners surviving `setContentView`/rebuild and applying
old root geometry to new field views.

The observer-ownership fix reproduced successfully in hot QA under
`home-observerfix-diagnostic-r1`: landscape recorded `globalLayout=3` and
`adapter=22`, while portrait recorded `globalLayout=4` and `adapter=29`.
Afterward, a 12-second idle run held the frame delta at zero and captured both
UiAutomator XML and PNG successfully under
`home-observerfix-idle-r1/idle-result.json`. Home platform release 0.9.26 r2
has SHA prefix `e3e1826…` and was hot-installed on the current Host068 same
boot; its 12-second gfx delta remained zero with XML and PNG captured. The
high-density portrait scroll r2 also passed at 900 × 1600, DPI 640/font 2,
using 53.5 dp tiles across three columns and a 40 px return swipe. The first
scroll r1 invalid-geometry result remains preserved as a negative result.
These are bounded Home/accessibility observations, not full-image acceptance;
0.9.26 is still not baked into the image.

The SystemUI startup ANR occurred at `19:13:25`, before the DPI run at `19:21`.
Its trace records the startup main thread awaiting SurfaceFlinger GPU priority
for 15.5 seconds while SurfaceFlinger shader warmup took 20.3 seconds; the
bounded classification is a GPU-priority FIFO wait behind a 20-second prime.
The new `new0011` cache patch passed its native-ARM test 1/1 and the existing
Android ordinary-UID-2000 checks passed 15/15. Those are patch-level checks,
not full-image acceptance. The full `8d` image build is active on Azure and
has not been accepted. The trace and classification are under
`QA/host067-gpu43-native-20261025/host068-default-memory-r1/home-idle-diagnostic-r2/systemui-anr-diagnostic/`.

An independent review marked the new fence-poll patch `ACCEPT_FOR_BUILD`: it
removes the capture mutex around `eglZeroWait`, but does not prove an ANGLE
hang fix. The inherited producer-submit/destructor race remains because stop
joins the worker but not the producer blit. A union native build completed from
backend `24ae1ecbf51fe1a2333d192d95ae5ba2e01f67398eeb67c07fbdd87889aad384`
with receipt prefix `a54e…`; package assembly, runtime, and promotion remain
pending. The new native3-component-teardown union build is ongoing and is not a
Host069 promotion. The older Host069 fence-only candidate remains held because
the concrete owner-stop race is pending a new patch.

The GPU43 three-component v1 strict-derive gate failed: five transitive
objects used a canonical preimage. The overlay-builder repair v2 recorded
9/9 compile checks, 14 postimage checks, and 23 total reuse checks. Together
with Host070 manifest `8fb0d990` and backend `77fac6…`, it passed the package
gate, but it is not installed or runtime accepted; the parent independent
review remains pending. Host071 Release8 built with SDK27, Home 0.9.26, and
Root 0.5.13 and passed build validation, but it has not been launched.

The latest private push is verified at HEAD `8d341f2`, with remote confirmation
that the repository is private at 13:12 UTC. The receipt is
`QA/private-push-8d341f2-20261025/push-receipt.json` with SHA prefix
`ee6140d8…`. Its strict audit covered 885 files with zero blocked artifacts,
zero high-confidence secret matches, seven benign findings, and 1,186
absolute-path warnings that remain a public-release blocker. This is a
repository/audit result, not a runtime or promotion result; the earlier
`4bce769` checkpoint remains historical.

After the campaign, the Host067 parent normal stop at 12:03:05 UTC recorded
`exitStatus=0`, `terminationMode=graceful`, `terminationReason=exit`,
`source=orderlyStop`, and `waitedForExit=true` for engine PID 33679 and session
epoch `88A837C5-FC12-4D00-9A89-6BA4D162CA35`. The engine was gone afterward while protected user VM PID
62587 remained alive. This is a bounded clean owned shutdown after the
campaign, not a native900 acceptance. The captured status receipt is
`QA/host067-gpu43-native-20261025/native-run-a/pre-host068-stop/final-status.json`;
the corresponding instance is
`QA/host067-gpu43-native-20261025/Instances/1b928c17-aae4-4acf-8a89-26603fdf862c/status.json`.

Evidence is under
`QA/host067-gpu43-native-20261025/native-run-a/`, including
`native19-a/collector-result.json`,
`native19-a/iosurface-correctness-verification.json`,
`native-dpi-stress900-r1/report.json`,
`native-dpi-stress900-r1/failure-classification.json`,
`root-scroll-r1/scroll-report.json`,
`restored-physical-rotation-r1/restore.json`, and
`home-idle-rotation-diagnostic/`, `idle-foreground-comparison-r1/`, plus
`controls-acceptance-r1/tap-result.json` and
`controls-acceptance-r1/mapped-k-r2-receipts.jsonl`, with the clean-stop receipt
under `pre-host068-stop/final-status.json`. Host068 memory/GPU evidence also
includes `host068-exact-memory-r1/initial-memory/`,
`host068-exact-memory-r1/memory-gpu60-r1/`,
`host068-default-memory-r1/probe4dd-after-dialog30/`,
`host068-default-memory-r1/probe-early-retry-update/`, and the
`host068-default-memory-r1/home-idle-diagnostic-r2/systemui-anr-diagnostic/`
trace. Home follow-up evidence includes
`host068-default-memory-r1/home-observerfix-diagnostic-r1/`,
`home-observerfix-idle-r1/idle-result.json`, and
`home-observerfix-high-scroll-r1/observation.json`. The latest private-push
receipt is `QA/private-push-8d341f2-20261025/push-receipt.json`.

### Previous checkpoint queue gates

- Complete the non-intrusive exact-2-GiB/default comparison across host memory,
  graphics, Root, Store, and lifecycle behavior. The guest MemTotal/heap and
  bounded draw observations are recorded, but no host-RAM or performance
  benefit has been established.
- Keep the failed padding-only repair as a negative result, validate the
  observer-ownership repair across the remaining high-density surfaces, and
  bake Home 0.9.26 only after the pending release and accessibility checks.
  The hot-installed r2 12-second idle result and the bounded 640 DPI/font 2
  portrait scroll result passed; full-image and wider accessibility acceptance
  remain pending. Preserve the first invalid-geometry scroll result.
- Repair the SystemUI startup ANR path identified in the preserved trace, then
  rerun startup, DPI, and Home idle checks. The `new0011` cache patch has
  native-ARM 1/1 and ordinary-UID-2000 15/15 checks, but the full `8d` image
  build is active on Azure and not accepted.
- Use a real physical display configuration for narrow portrait testing; do not
  relax the native geometry gate or infer a crop/scale fix from the logical
  `wm size` failure.
- Complete high-density notification, media, volume, power, keyguard, and
  remaining SystemUI accessibility and interaction checks.
- Obtain a fresh fenced 900-second lifecycle run with fresh Metal metrics and a
  clean owned shutdown. The 14.013524-second observer and Host066 forced stop
  are non-acceptance results.
- Add a physical-present measurement that separates guest callbacks, player
  counters, and Android display-mode metadata before claiming 240 FPS.
- Finish the native3-component-teardown union build and resolve the concrete
  owner-stop race before any Host069 promotion. GPU43 v1 strict-derive failed
  on five transitive canonical-preimage objects; the v2 overlay-builder repair
  and Host070 package gate passed, but it is not installed or runtime accepted
  and parent review remains pending. Host071 Release8 is build-validated but
  not launched. The older fence-only candidate remains held; package receipts
  are not runtime evidence.
- Keep account authentication, Store download, Play Integrity, arbitrary
  third-party/game-memory access, and full host control/key-map/macro and
  constrained-resize acceptance explicitly unverified; the current Controls
  Editor evidence covers only bounded single-tap and physical-`K` recording.

Earlier Host062, Host063, Host064, Host066, Host059, and cleanup results remain
in the timeline below. This checkpoint does not replace those records or claim
Play Integrity, account authentication, downloads, arbitrary memory access, or
physical 240 FPS.

## Host059 final QA baseline, 25 October 2026

The Host059 final QA used the composed final792 guest with Home 0.9.24 and
Root 0.5.11. The exact evidence is recorded in [Host059 final QA](Host059-20261025-QA.md).
This section is a historical Host059 baseline; the current status is recorded
in the checkpoint above.

The cross-UID root check completed in one boot. A requester received UID 0 and
read an authenticated 32-byte canary owned by a distinct target UID and PID.
Both run-owned probes were removed during cleanup. Play Store launched its
unauthenticated sign-in activity in the same boot. This covers the bounded
canary and Store launch only. It does not report account authentication, a
Store download, Play Integrity, or an arbitrary third-party or game memory
read.

The SystemUI run restored the guest but returned
`completed_with_incomplete_surfaces`. At high density and font scale, the
notification-row and media-carousel checks were incomplete. The high volume
capture clipped its output-device text. The first high physical-key app-switch
readiness check was incomplete, although a later high-density Recents capture
was recorded and no Quickstep crash was observed. Bottom-edge checks were
incomplete. Keyguard was unavailable and the power-menu case was skipped under
the assistant policy.

The display-first workload reported a 240 Hz active mode at completion and
235.5 draw callbacks per second with zero GL errors. Its raw result explicitly
marks frame metrics as not being a present measurement. Native900 R1 stopped
at the storage guard. R2 failed after 681.95 seconds when the Quick Settings
semantic action timed out, then exited the engine cleanly with all processes
gone. The run is not a native900 acceptance. Production promotion remains
pending the unresolved system surface checks and the Android-only Root
cold-boot activation gap.

A later GUI start was refused by the duplicate-process preflight after its
three-second process inspection timed out. It did not launch an engine and is
not a new runtime result.

Native900 R3 used the Home and Settings workload and failed after 228.16
seconds, after boot at 184.787 seconds. It recorded boot-fenced root UID 0,
ANGLE Metal, IOSurface transport, sequence 122, and a clean engine exit, but
no fresh frame after the static-screen transition. Review identified a test
expectation flaw: the runner checked a ten-second idle window before requesting
the owned transition, which is invalid for an on-demand static UI. The
test-only correction in commit `5669b1af707790d84ebd1e68a6b0eea0f0014dc6`
requests and verifies a fresh frame for each owned transition. R3 remains a
failed run, and the correction does not establish a native900 or GPU-stability
pass.

R4 passed the scoped 900-second Home and Settings frame-per-transition
transport baseline on the unchanged final792 candidate. It ran for 900.764977
seconds across 92 contexts, required a fresh frame for each owned transition,
and returned nonzero pixels in all three bounded 1600 x 900 IOSurface probes.
The receipt also records ANGLE Metal, root UID 0, a clean engine exit, netsim
cleanup, and no candidate changes. This is a transport and lifecycle baseline
for the existing candidate. It does not validate the newer guest source,
establish a 240 FPS game workload, or promote the candidate.

The newer guest build at source commit
`2d3f5c7174bd81a2fc13f4ae328e840ce83e657b` failed before export in its Kotlin
Volume, Root, and font-scale build scope. Its fix is in progress and has no
runtime evidence. R4 did not run that source. The separate R2 SystemUI stress
failure remains a separate result and is not relabeled by R4.

The follow-up source commit
`637b07dddf6fc5a85f30b74445e6f9c936af9cb9` contains the finalizer fix for the
duplicate optional guest-export receipt. The focused finalizer checks passed 13
tests, and the bounded static policy checker passed across 30 host Swift files.
The AOSP
build from source commit `59b5264cfe4409019cda45f5fd38b1200f465674` compiled
277 of 277 requested targets, but finalization failed closed because the
receipt contract expected 39 export files and observed 38 after a duplicate
permission receipt. The failed logs are preserved under the guest-59b5264
accessibility QA record.

A fresh full source archive for commit 637b07dd was verified with SHA-256
`70e826752a55959cd6c7d813bd08471050aa360f8a469d246ffc16726145cf22`. Its
Azure run completed at 05:31:36 UTC with exit status 0 and a verified local
38-file export. The exported guest was composed into the Host060 candidate
described in the current checkpoint above. It has not been boot-verified or
accepted as a new runtime or UI result.

A short diagnostic on the existing final792 package recorded the high-density,
font-scale notification geometry before clean exit: AmbientState stack end
height 357 px, first-row minimum height 406 px, shelf 192 px, and divider 8 px.
The available stack budget was 357 px, while the required row, shelf, and
divider budget was 606 px. The same Android-only scan still found the Root
package stopped, confirming the startup gap. This is diagnostic evidence for
the old candidate, not a new UI acceptance result.

The existing GPU0042 packaged marker still carries the GPU0041 marker hash.
The native object supports the identity path, but the packaged candidate
still requires the source correction and runtime acceptance. The separate
Host060 host-side core gate and GLES probe above do not promote this guest
package or prove physical presentation.

## ROOT-001 — Ask when an app requests root

- Status: **The current Host066 D13 r2 fresh boot reached a foreground
`RootConsentService` before parent actions, and its native Allow-once route
passed the owned cross-UID canary with UID 0, distinct requester and target
UIDs/PIDs, a matching marker, and clean cleanup.** The same boot launched the
unauthenticated Play Store sign-in activity. This supersedes the older status
line that described Host062 compilation and a pending finalizer; those records
remain historical. High-density Root details body-scroll reachability, account
authentication, Store download, Play Integrity, arbitrary third-party or game
memory access, and full-image promotion remain unverified.
- Requested by the user on **21 October 2026**.
- Scope: Android root daemon, `su` client, and MeoMeo Root consent UI.

### User requirement

When an application that has not been granted root requests it, show a consent
dialog with **Allow** and **Deny**. The user must be able to decide at that point,
without opening MeoMeo Root first to grant access manually.

### Implementation state (21 October 2026)

Source now contains an authenticated pending-request flow in the daemon and
`su` client, a native consent activity, and a boot-started foreground service
with bounded long polling. The dialog offers Deny, Allow once, and Always allow.
The daemon binds the decision to the actual socket peer and request ID. Manual
grant/revoke management remains available. These changes are not a verified
runtime result until the rebuilt image passes the acceptance criteria below.

The 22 October disposable-instance check found another startup boundary: a
host-driven replacement of the platform-signed Root APK left its consent
watcher stopped. The host updater now explicitly requests foreground-service
activation after verifying the installed APK, including the already-current
digest path. Eight focused updater tests pass. An activation acknowledgement
is not proof that a dialog appeared or a command was approved.

The subsequent disposable b659-image run verified the native request dialog
before opening the manager, Allow once, a second prompt after Allow once,
Always allow, persistence, revoke and Deny. An ordinary test app received
UID 0 through app-facing `su` and read its own 32-byte memory canary while
Play Store was running in the same boot. This is scoped to the test app's
own memory. Timeout, disconnect and disabling root denied access, but exposed
a stale consent dialog. Root 0.5.3 contains an event-driven dismissal repair.
Its first checks covered compilation and packaging; the platform-signed
rerun below provides the runtime observations.

The platform-signed 0.5.3 rerun subsequently verified automatic prompting
without opening the manager, Allow once, Back/default deny, broker timeout,
requester disconnect, disabling root while pending, a persistent grant and
revoke. The stale prompt disappeared in the lifecycle cases. The ordinary
probe again received UID 0 and read its own 32-byte canary. The host activated
the foreground watcher; this run does not isolate Android-only boot activation.
The initial persistent-grant tap timed out before a decision and is retained
as an inconclusive input attempt; its stabilized retry and subsequent
grant/revoke checks passed. Play Store, Google Play services and the root
watcher were present in the same boot. Store account/download behavior and
device attestation are outside that package/process observation. The primary
instance remains protected until the complete image and GPU gates pass.

The complete 44b7 image was then tested in a fresh disposable boot with the
same Root 0.5.3. Actual captures show the native Play Store sign-in screen
before and after an ordinary application's Allow once request. That app
received UID 0 and read its own 32-byte memory canary. The boot identity stayed
unchanged throughout. No account login, Store download or Play Integrity
verdict was tested. Root Manager was also captured with matching search,
no matches, clear-search recovery, keyboard focus, and light/dark appearance.
The cleanup restored the foreground consent watcher and returned to Home
with no persistent grants. This restoration does not establish Android-only
clean-boot activation. Compact layout and accessibility review continue.

The later Root 0.5.4 check isolated Android-only startup: `adb reboot` changed
the guest boot ID while the engine PID and host session epoch stayed the same.
Before opening Root Manager in the new boot, its consent service was already
foreground and its recorded caller was the Root package itself. An ordinary
test app then received the automatic dialog. Allow once returned UID 0 and
matched its own 32-byte canary; a second request prompted again and Deny
returned exit 125. The probe was uninstalled and Home restored with the
watcher still foreground. This closes the isolated-boot check on that
disposable updated-APK fixture; it does not validate the complete new system
image, Root's large-text layout, or the GPU rollout gate.

### Acceptance criteria for implementation

- Identify the requesting application in the dialog and bind the decision to
  the actual caller and its pending root request.
- Allow permits the pending request to continue; Deny returns a clear rejection
  to the requesting application.
- Dismissing the dialog or reaching a bounded timeout must not grant root.
- Retain manual grant/revoke management and respect the global root switch.
- Verify the dialog, approval, denial, timeout, and subsequent permission state
  with an ordinary Android test application in the running guest.

Allow once approves the waiting command. Always allow adds the UID to the
existing persistent grant list. Deny and dismissal must leave it ungranted.

### Scheduling

The user authorized implementation together with Android 16 SystemUI
modernization. Do not mark complete based on an APK compile or protocol unit
test alone: verify startup after boot without opening the manager first.

## UI-002: Android 16 system modernization

- Status: In implementation; OS build passed, rendered and runtime acceptance
  remain pending.
- Target: coherent guest design informed by Pixel Android 16, iOS 26/27 and
  current Huawei research, using Phosphor system glyphs. See
  `GuestVisualDesign.md`; the pinned Android 16 r4 platform remains in use.
- Scope: SystemUI, launcher, root app, shared overlays, supplied default
  wallpaper, and the revised Player icon. Settings stays largely intact.
- Acceptance includes density/font-scale, light/dark, orientation, IME,
  navigation, root consent, notifications, Quick Settings and Play Store.
- Host GPU must remain enabled. A native window or guest composition failure
  is a runtime blocker, not a reason to switch to software rendering.
- Source publication: private `iamducnhat` repository, with licensing,
  provenance and private-artifact review before any future public release.

### Current acceptance boundary (22 October 2026)

The current Linux build (`b659fd84-e90a-47a4-b0d0-6c723644055f`) integrates
Home 0.9.2 and Root 0.5.2 into the complete SystemUI image. The image and
support inputs have downloaded with their full SHA-256 values verified;
all 20 emulator-input inventory checks pass. The fresh userdata seed belongs
to this build. These are export-integrity results, not boot acceptance.
The platform-signed app resource checks pass for the density/font, RTL, IME
and lifecycle changes.

The host now rejects a resolution/DPI combination that leaves either logical
display edge below 225dp, before AVD creation or launch. It preserves supported
high-DPI layouts and reports the calculated workspace instead of silently
changing the configuration. Focused validation and runtime-preflight tests
pass; rendered failure-state verification remains pending.

The private `new0018r1` candidate reproduced a Host GPU failure. LLDB observed `EXC_BAD_ACCESS` at
`FormatBase::actualAngleFormat()` with a null format receiver, reached from
ANGLE Metal's framebuffer blit. The render target existed but its `mFormat`
was null. This is a confirmed fault location, not proof of the underlying
cache/lifetime cause. Neither occlusion nor an EGL lock deadlock has been
established as its cause. The diagnostic VM ended after debugger detachment;
it did not supply a clean-shutdown or visual-acceptance result.

The isolated `new0019` ANGLE library now rebuilds successfully from pinned
dependencies. The patch refreshes and validates the Metal read attachment
before the framebuffer blit. Its first 900-second native IOSurface workload
with Home 0.9.2 / Root 0.5.2 reached normal shutdown (runtime exit 0, no forced
netsim cleanup), with hardware ANGLE/Metal and unchanged package bytes. The
test itself **failed**: its three early pixel probes sampled black outer-edge
regions. A separate authenticated IOSurface snapshot showed actual Home
content, but does not replace the failed in-process gate. The harness now
samples bounded interior regions across the workload; the corrected long run
remains pending. This is a repair candidate, not a production stability claim.

The booted image confirms the Compose QS and expressive-tile flags are active,
along with the product resource overlays. Real QS tiles, editing, notifications
and media controls were inspected semantically. With normal window blur, ADB
and virtual-display captures can retain the underlying app pixels. A temporary
blur-disabled diagnostic rendered the real QS and notifications, but is not
normal-path acceptance and was restored. All four RenderEngine blur algorithms
showed the same capture mismatch. The baseline ANGLE comparison reproduced
the blit stall through the same Metal framebuffer path. Independent captures
did not provide a frame during that stall. A real Metal-texture regression
then identified a concrete source defect: the pinned RenderTargetMtl move
constructor moved the texture but omitted its format pointer. The unpatched
object loses its format on move and vector relocation; the single-field
new0020 repair preserves it. The signed new0020 EGL pixel regression passes.
This establishes the move defect and a bounded regression result; actual guest
blur rendering and long-run stability remain pending.

The next disposable run loaded the exact signed new0020 ANGLE library
(`726a182d…0849be`), confirmed Apple M3 Pro hardware rendering, and booted the
complete b659 guest with the host-updated Root 0.5.3. With blur unchanged at
its default, Quick Settings appeared in the native UI hierarchy while the
actual Mac window and ADB image retained Home pixels. A separate native
IOSurface snapshot completed at sequence 271 but also showed Home. The
two-second engine sample did not reproduce the earlier blit fault stack.
The move repair therefore does not yet satisfy the normal-blur visual gate.
This fixture uses a fresh 8 GB test data partition after the 16 GB launch was
refused by the disk-space preflight; it does not change the primary instance.

A subsequent fenced run captured SurfaceFlinger both before and after the
QS trigger. The shade became an active full-screen CLIENT layer with a
51-pixel background blur; the display changed from device composition to
client composition. A post-trigger authenticated IOSurface capture at
sequence 844 still showed Home. ADB captures changed no pixels below the
status bar. The engine log also recorded an IOSurface GPU blit error 0x506.
This narrows the next investigation to the composition/output path, without
identifying its cause yet. The parent then stopped the disposable engine
through the emulator console protocol. The host reported the externally
ended session as failed; the ADB acknowledgement is not a runtime exit-code
or long-run acceptance result.

An actual Home capture exposed a separate wallpaper defect:
the framework's large-screen resource qualifiers selected the old image.
Fixing only the launcher or setting a wallpaper through ADB does not satisfy
the default-image requirement. The framework RRO now contains a single copy of
the supplied photograph and aliases for the three relevant AOSP qualifiers.
Build validation checks the generated vendor RRO rather than assuming its
resources are merged into the base framework APK. Offline mapping checks do
not establish activation by the running OverlayManager. Source inspection
also found that WallpaperManager raw-decodes this resource: drawable XML
bitmap wrappers are incompatible with that path. They are being replaced by
compiled value references to the single JPEG. The previous 79d52 export is
retained as build/integrity evidence, not final wallpaper acceptance. The
subsequent 44b7 build completed with exit 0 and its image/support inventory
downloaded and verified. It includes Root 0.5.3 and the compiled wallpaper
references. The composed ANGLE0020 package passed file-integrity validation;
fresh-boot default wallpaper was subsequently verified in the running guest.
The active framework overlay resolves `default_wallpaper` to the supplied
JPEG, its raw bytes match the source photograph, and BitmapFactory decodes
the original 3648×5472 dimensions. Actual Home captures show that photograph.
The temporary resource-probe package was removed after the check. These
observations satisfy the wallpaper-specific gate, while SystemUI rendering
and the complete UI matrix remain pending.

The first live Home/Root accessibility matrix captured baseline, 480/640 DPI,
large-font and low-DPI states. It found real clipping at 640 DPI with font
scale 2.0 in Home and Root, plus inconsistent text alignment in Root's RTL
layout. The baseline Root header also left too little space for the app list.
Root's compact layout is implemented in source; the large-font and RTL
repairs and their platform-signed runtime rerun remain in progress. The
portrait cases were left unvalidated because the screenshots remained
1600×900; a separate real-rotation check must establish portrait dimensions.
An initial unsupported locale command was corrected to per-app locale
commands and the failed attempts are retained. The fixture remains alive;
a final ADB command aimed at the default server briefly misreported the
device as missing. Checking its recorded private endpoint confirmed the
same boot and a running root watcher. No process-exit result came from that
mistargeted command.

The primary instance remains stopped and protected. Do not mark ROOT-001 or
UI-002 complete, adopt the candidate, claim a passed 900-second run, or use
software rendering to satisfy this gate. Rebuild the affected GPU path and
perform fresh native IOSurface, consent, Store and rendered UI checks first.

The signed new0021 diagnostic libraries passed their bounded ANGLE Metal
texture regression, but failed the real normal-blur QS visual gate. A fenced
native capture at sequence 279 completed successfully and retained Home
pixels, matching ADB. Forcing client composition still allowed Home and Root
to render different pixels. With that composition mode held constant, normal
blur retained Home, temporarily disabling blur rendered the real shade, and
restoring blur returned to Home. The diagnostic toggles were restored.

A second disposable instance used the same guest image and GPU libraries with
only native IOSurface capture disabled. Its actual child environment and zero
capture-blit counter confirmed that isolation. It also retained Home when QS
was active. The native capture path is therefore not necessary to reproduce
this failure. This was a bounded Host GPU diagnostic using the readback
display path, not an accepted production fallback. Both instances were
stopped through native controls after their respective comparisons. No clean
runtime exit code or long-run acceptance is inferred from the Stop action.

The next guest build includes AOSP's actual RenderEngine GL/Ganesh blur pixel
tests to distinguish blur rendering from the later display handoff. Their
fixed 50-pixel radius does not cover every live QS radius. Test counts,
non-skipped pixel assertions, blur enablement and the actual hardware renderer
must all be verified; a zero-error diagnostic counter alone is insufficient.

The actual AOSP GL/Ganesh matrix has now run on the M3 Pro with signed
new0021 libraries. All three full-buffer radius-50 cases failed their center
pixel assertions: the expected red/green blend remained pure red or green.
All three 1×1-layer blur cases and two non-blur red-fill controls passed.
Each case ran one test without a skip; PID-scoped logs confirmed Kawase blur
enabled and the ANGLE Metal M3 Pro renderer. The isolated guest test directory
was removed and its absence verified. This reproduces a blur-output defect
inside RenderEngine before SurfaceFlinger posting and native capture, while
leaving shader, uniform, temporary-target and backend causes unresolved.

A separate strict diagnostic was then built from the pinned AOSP source and
actually run on host008/new0021. All eight cases executed without skips:
radius 6 passed for both Kawase algorithms and both color/buffer sources;
radius 51 failed for all four combinations with a sharp red/green boundary.
PID-scoped logs again confirmed Ganesh and ANGLE Metal. This narrows the
isolated failure to the large-radius temporary-image path rather than all
blur sampling. It does not establish that live Quick Settings is correct.
The isolated binary/XML were removed from the guest after collecting the
result. An opt-in backend trace is being prepared to inspect actual uniforms,
texture bindings and target dimensions without changing GL state or adding
production CPU readback.

Source repairs now include Home 0.9.3, Root 0.5.4 and status-bar geometry in dp
instead of font-scaled sp. Home's grid capacity is based on touch targets,
so large labels no longer reduce a sufficiently wide Home from five columns
to three. Root uses compact and large-text layouts with RTL text alignment.
Platform-signed rendered reruns remain required. The first combined AOSP
attempt compiled successfully but failed post-build validation because its
Home version contract still expected 0.9.2; that attempt is retained and the
contract has been updated for the retry.

The retry `38e449a0-bce5-403e-ad6d-e9cc8ed486f7` subsequently completed the
build and offline export validation. Its verified system image hash is
`1094db6071a47084d1766e60f889b85743e20980ddbe8165aea1bc38176e5bc5`;
the frozen export contains platform-signed Home 0.9.3 and Root 0.5.4.
That export has not yet passed boot or visual acceptance. The live 0.9.3
upgrade kept five Home columns at 640 DPI/font scale 2, but Root 0.5.4 still
pushed its switch and app search out of the first viewport. Root 0.5.5 now
has a source/local-build repair for that layout; platform signing and an
actual rendered rerun remain required.

## INPUT-003 — Game controls and editable key maps

- Status: **In implementation; requested 22 October 2026**.
- User target: a complete, polished control experience comparable to
  BlueStacks, including controls, key bindings and editable key maps.
- Preserve native SwiftUI host controls and the separate Android input canvas.
- Provide named per-game profiles, direct placement/editing on the guest
  display, key recording, conflict feedback, show/hide and opacity, validated
  import/export, duplicate and reset.
- Implement the actions through real input: tap/hold/repeated tap, swipe,
  directional movement, continuous joystick and MOBA skill aiming/casting,
  mouse pan, scroll and pinch. Movement and skills must work simultaneously.
- Keep typing, IME, Mac Command shortcuts and normal keyboard navigation
  usable. Focus loss, editing, profile changes, stop and session replacement
  must release the contacts and keys owned by the control layer.
- Coordinate pointer ownership with mouse, gestures and macro playback;
  silently reusing another input source's touch ID is not acceptable.
- Acceptance requires deterministic planner/persistence tests, actual native
  editor states and real Android input-event observations. A list of control
  names or a static overlay is not completion.

Host025, 23 October: the editor now opens in a separate UUID-scoped native
WindowGroup, with a supported-tool List and information/property Form. The
previous Android snapshot canvas was removed. Typed drag payloads target the
existing player's live Android surface and are fenced by device and editor
session. Marker movement preserves endpoint vectors; swipe endpoints can be
moved separately. Editing removes the normal input representable and releases
its contacts through dismantling, without changing the Metal renderer.

The installed SDK 27 debug package passed 33 focused workspace, persistence,
contact-coordinator and instance-architecture tests. Actual Mac captures cover
the separate window, empty selection, keyboard List navigation, native key
focus, recording Space, Save via Command-S, persisted mapping selection after
a process restart, invalid-key Save/Done gating and Cancel returning to the
player. Inspection found and fixed a clipped sidebar, invisible selected icon,
missing coordinate-slider AX labels and nonfunctional saved-marker selection.
The final package and installed executable hashes match. Source audit and the
bounded host UI policy check passed. Evidence is in the local
`qa/control-editor-20261023` folder alongside the Android16Expressive working
artifacts. The policy check is not visual or accessibility acceptance.

This is not completion of INPUT-003: cross-window dropping onto a running
Android guest, simultaneous game input, focus/session contact cleanup in a
live guest, dark/contrast/VoiceOver coverage and a long gameplay run remain
unverified. The Mac had roughly 2 GB free and no guest was started below the
existing storage safety gate. No software renderer or image change was used
for this host editor task.

The host005 packaging candidate includes the current controls integration.
Seventeen planner/model tests cover independent profiles with many inactive
bindings, ten simultaneous contacts, bounded capacity rejection, one-contact
WASD transitions, continuous joystick updates, simultaneous aimed skills and
portrait geometry. This is source/package validation. Real Android event
observations, editor screenshots and focus/session cleanup checks remain
required before this item is complete.

Further source review found two boundary cases: a static-frame editor preview
could compete with the display transport, and planner contacts admitted after
a mouse or pinch contact could exceed the backend's ten-contact capacity.
The cached IOSurface path and atomic manual admission have focused passing
tests, but independent review still found a pin-acquisition race and planner
state committed before combined capacity validation. Those remaining cases
are being repaired before host006 packaging. Macro playback now invalidates
its generation before cancellation, so queued events from the previous run
cannot reacquire contacts; live input verification is still required.

Subsequent source review repaired the remaining transactional admission and
assignment cases. The planner now consumes the coordinator's actual physical
contact assignments, checks the combined ten-contact capacity, preserves a
running timed action after failed admission, and defers an unrepresentable
profile transition atomically. The focused planner/coordinator rerun passed
32 tests. These repairs and the cached-preview pin change await the host006
build and actual input-event checks; the earlier host005 binary lacks them.

Host008 opened the editor directly as a native sheet and refreshed its
authenticated static preview twice without Android input. Actual keyboard
testing exposed a separate failure: typing `w` changed the text field but
did not update the control binding; Tab cleared it and Apply remained
disabled. Cancel/Escape reset the draft without dismissing the sheet.
These are open runtime findings, with before/empty/invalid/focus captures
retained. The next editor revision must repair native key capture and sheet
cancellation before real Android input-event acceptance.

## WINDOW-004 — Resize the player to its Android canvas

- Status: **In implementation; requested 22 October 2026**.
- In a normal window, the Android image must meet the display region's edges
  without letterboxing while the window remains resizable.
- Constrain the Android canvas aspect, then account separately for the
  measured title/toolbar, status area, error banner and any other host chrome.
  Applying the guest ratio to the entire window is insufficient.
- Use the actual incoming guest frame dimensions, with configured dimensions
  before a frame exists. Handle portrait/landscape, resolution changes,
  native zoom, screen bounds and leaving full screen.
- Preserve manager/per-instance identities and native window lifecycle.
- Acceptance includes pure geometry tests, actual before/after window
  captures, resizing in both directions, dynamic chrome and a running guest.
  A fixed window size or a stretched Android image does not satisfy this item.

The host005 candidate contains the native window delegate bridge and measured
canvas/chrome geometry. Eight geometry tests pass, including portrait minimum
sizes and available-screen bounds. The actual window/content-layout relation,
resize behavior and fullscreen transitions still require runtime screenshots
and measurements; these tests alone do not establish an edge-to-edge result.

Actual host005 captures did expose about 94 pixels of black gutter on each
side of the normal landscape window. The restored-frame reconciliation kept
the raw content width even when the Android canvas had been fit to its
height. Commit `01f4902` instead fits both canvas dimensions before rebuilding
the window frame around measured chrome. An isolated geometry calculation
and the static policy check pass. Actual after-patch resize, native zoom,
fullscreen, error-state and keyboard checks await host006; the earlier
runtime gutter is not accepted as the requested result.

Host008's actual window changed the failure to top/bottom gutters. Review
then confirmed that AppKit's screen-coordinate content rectangle had been
compared directly with its window-coordinate content-layout rectangle.
Commit `498d729` normalizes those coordinates, with 12 geometry tests passing.
The corrected runtime still requires actual measurements, both resize axes,
native zoom, fullscreen return and error-state acceptance.

A separate actual portrait check found another display boundary. Android's
logical display and ADB PNG became 900×1600 at rotation 1, while an
authenticated native capture at sequence 97 remained 1600×900 and showed
the portrait Home sideways. The current transport metadata has no orientation
field and the Metal presentation path applies no rotation. This is a real
portrait presentation failure, not a reason to rotate only the window frame.
Landscape rotation settings were restored. A Mac window capture obtained
after the separate snapshot subscriber was black; that observation does not
by itself establish that rotation caused the black host frame.

## Current integrated QA update — 22 October 2026

The latest run38 full OS candidate has now completed an actual guest boot.
That supersedes the earlier export-only boundary above, but it remains a QA
candidate rather than a primary rollout. The run used Host GPU engine 11085
with boot receipt prefix `61ed…`, and managed Root 0.5.6 is installed. Actual
guest observations include the supplied default photo and the Play Store icon.
Play Store sign-in and device attestation/Play Integrity remain unverified.

Host009's bounded control run recorded 107 non-zero tests as passing. Escape
dismissal also passed twice through actual interaction. The editor still has
an open runtime issue: the right inspector can be off-screen, which prevented
an actual capture of the editor sheet through that path. A native zoom run did
produce an actual edge-to-edge screenshot, but its geometry JSON was recorded
before the callback and is stale; geometry acceptance remains open while that
receipt is repaired.

Root 0.5.7's actual `dp²` source repair is commit `52385e0`; platform build v3
has the receipt prefix `d4b1…`. It remains pending an agent-run rendered QA,
so the source and build receipt is not a runtime acceptance claim.

The strict GPU matrix remains four passes and four failures across the radius-6
and radius-51 cases. The wrapped GPU-copy A/B run produced the same result, so
no copy change has been adopted. The 0024 diagnostic query was prepared but
has not run. The existing 900×1600 portrait/presentation failure remains
open, primary rollout remains blocked, Host GPU acceptance is incomplete, and
there is no 240 FPS claim.

## Host012 actual controls and window QA — 22 October 2026

The Host012 candidate was built from the recovery source chain
`a2f6afc` → `4d6c404` → `0fe2b0f`. Its focused suite recorded **114/114
tests passing**, including the 20 `ControlModelsTests` cases and the updated
key-release path. The actual QA fixture was a disposable b629 Host0021
instance with a fresh UUID; it was stopped and quit through native controls
after the checks. The verdict is retained at the external fixture path
`azure-run-b629d4e8-2497-40b9-9e9f-97f67dec4887/b629d4e8-host012-ui-qa-20261022/parent-host012-ui-verdict.json`.

The native SwiftUI editor was checked in empty, populated and recording-focus
states. At the **940 × 705 pt** sheet size, Cancel and Apply were fully visible
without clipping. The native file importer accepted an advanced four-marker
profile. Recording `w` followed by Escape retained the binding and kept the
editor open; Apply returned to the player and persisted the fixture profile.
The Phosphor pinch hint now renders the `arrows-in` glyph instead of a missing
asset. The retained captures are `parent-host012-editor-empty.jpeg`,
`parent-host012-editor-populated.jpeg` and
`parent-host012-editor-record-focus.jpeg` in that fixture directory.

Native keyboard input also passed the bounded checks. A short Space press
produced exactly one `key_down` and one `key_up`. A one-second Space hold
ended with `key_up`, and the delayed event export matched the immediate export
without requiring a focus change. Android's ordinary key-repeat events while
the physical key remains held are expected. The corresponding evidence is in
`parent-inputprobe-space-short.json`, `parent-inputprobe-space-after-release.json`
and `parent-inputprobe-space-delayed.json`.

This QA did not establish simultaneous native `W+J` acceptance because of the
Skylimit automation API boundary. It also did not establish 240 FPS, a long
Host-GPU stability run, or the 900-second GPU gate. A stale-frame warning was
visible in the populated editor capture and is retained as an observation.
The run is an isolated QA fixture and is not canonical D53 adoption. These
limits keep INPUT-003 and the Host-GPU rollout open even though the tested
editor, key-release, file-import and bounded keyboard paths passed.

The separate Root 0.5.8 b629 acceptance report is recorded at
`qa/root058-b629-full-image-acceptance-20261022/acceptance-report.json`.
It is a completed-with-observations report for the Host011 UI fixture, not the
Host012 control fixture. App-facing RootProbe returned UID 0 and read its own
32-byte canary after Allow once, was denied after revoke, and returned UID 0
with the canary again after reboot; the probe was removed afterward. The Play
Store sign-in surface was visible, but no account was signed in. The report's
`image_sha256` is the ordered image-inventory digest
`83aaf1f649d16559e139cc92629ba8dd229fdadb75ddd5f2a8a3f96d6ef0f9a1`, not a
`system.img` byte hash. The identity clarification records the separate
`system.img` digest `4e7c031226214a00130ddf14f12be2538d8159e3f8e406ec84bf82dd9173f0c9`
and the managed system manifest digest
`5e71e2d021b6a5588354af861b1fa1efe58e9a9d18a145066f996ea8416f6a80`.


## GPU0027B intermediate blur observation — 22 October 2026

The parent ran the exact `HostGpuGanesh/BlurDiagnosticTest.radius51_colorSource/Kawase`
case on a fresh native Host012 instance with the GPU0027 backend. The run
completed with one test failure, zero skips, and a stable engine/session/boot
binding. The test took 225 ms; this is a correctness probe, not a performance
benchmark. The native process and temporary guest probe were cleaned up.

All four observed 40 × 23 intermediate surfaces contained mixed edge colors:

| Blur draw | Left RGB | Right RGB |
| --- | --- | --- |
| 1 | 153, 102, 0 | 102, 153, 0 |
| 2 | 156, 99, 0 | 99, 156, 0 |
| 3 | 141, 114, 0 | 114, 141, 0 |
| 4 | 136, 120, 0 | 120, 136, 0 |

The native sampler object used linear filtering and clamp wrapping. The final
AHardwareBuffer test still read a sharp red/green edge: 255, 0, 0 and 0, 255, 0.
This narrows the observed failure to the final draw or subsequent handling of
its target. It does not establish a vertex-buffer, sampler or synchronization
root cause. Candidate-only native readback synchronizes the GPU and may affect
timing; it is not enabled in the production display path. The FBO local/global
numbers happened to coincide in this run.

The earlier GPU0027 attempts exposed two packaging errors before a valid
probe could run: missing required `kind` fields in two manifest entries, and
a translator archive containing only the replacement object, leaving
`SamplerData` unresolved at library load. Both were repaired. The fixed backend
passes actual `dlopen(RTLD_NOW | RTLD_LOCAL)`, strict code-signature verification,
and the Swift managed-system verifier. The old userdata was preserved; its
package-migration refusal was respected and a new UUID was used for GPU0027B.

Evidence is retained under
`final44-gpu0027b-intermediate-raster-probe-20261022/parent-radius51-intermediate-pixels/`,
including `binding-verdict.json`, `intermediate-verdict.json`, the test XML and
native log window. The fixture root also contains an actual player screenshot.
GPU0027 failures are retained
in the separate original fixture. The primary device remains unchanged. No
normal-blur visual acceptance, 900-second stability pass, 240 FPS result or
production GPU adoption is claimed.

## Host013 failure handling and Host014 build status — 22 October 2026

The Host013 disposable failure fixture used the intentionally invalid
`libgfxstream_backend-3141e39c.dylib`. The native log reached the terminal
markers `Could not initialize Opengl ES Emulation! (Error: -1)` and `Could not
start renderer`. The actual failure surface showed the failed state with
**Try Again** and **Open Runtime Log**; the engine process was gone and the
session file was removed after teardown. Evidence is retained in
`host013-startup-failure-qa-20261022/parent-fatal-engine.log`,
`parent-actual-failure.jpeg`, `parent-failure-active-window.jpeg` and
`parent-failure-session-observations.json`. This is a completed failure-path
acceptance for Host013. It does not establish normal guest rendering.

At the first Host013 normal-boot checkpoint, the rendered UI gate remained
pending. That normal-boot capture was black while the player had not been
activated and allowed to receive a frame; occlusion was therefore not ruled
out. The captures
`final44-gpu0028-final-raster-state-probe-20261022/parent-host013-normal-boot.jpeg`,
`parent-host013-after-home-action.jpeg` and `parent-host013-after-raise.jpeg`
are historical evidence for that incomplete checkpoint and must not be
described as proof that the Home UI rendered. A later separate reboot produced
the first visible Home checkpoint recorded below. Host GPU acceptance,
long-run stability, and normal-blur visual acceptance remain open.

Host014 was built from source commit `5b26631` with the inactive-placeholder
contrast fix and concise Host GPU startup copy. Its receipt records 122/122
focused tests, macOS 27 policy pass, SDK 27.0, and deep strict codesign at
`AppBuild-finalhost014-20261022/finalhost014-receipt.json`. The artifact has
since completed the isolated failure-path runtime check. The stopped failure
fixture was repointed to the Host014 executable while keeping the failed
backend and guest package unchanged; preparation is recorded in
`host013-startup-failure-qa-20261022/parent-host014-override.json`, and the
actual result is recorded below.

The GPU0028 final-raster probe ran the native Host GPU path with one test,
zero skips, one failure and a 0.233-second duration. The binding remained
stable, the guest probe was removed, and software rendering was not requested.
The final pixel probe still observed a sharp red/green edge (`255,0,0` and
`0,255,0`), so this run is a correctness failure for the blur assertion, not
a performance result or a production root-cause finding. Raw VBO bounds and
the corrected clip-space corner set were valid. The evidence is
`final44-gpu0028-final-raster-state-probe-20261022/parent-radius51-final-raster/final-raster-verdict.json`.

The derived `rt_pos` lines in that JSON are explicitly invalid evidence. The
probe used `x*RTAdjust.x+RTAdjust.z` and `y*RTAdjust.y+RTAdjust.w`, while the
shader uses `x*RTAdjust.x+RTAdjust.y` and `y*RTAdjust.z+RTAdjust.w`. Any
diagnosis based on the invalid derived positions is excluded. The corrected
raw VBO positions and clip vertices are the basis for this observation.

The Host012 keyboard checks proved bounded key-down/key-up export, but they did
not prove actual window keyboard focus or FKA behavior. In the relevant check,
Tab remained focused on the window. Do not claim a focus transition or full
keyboard-navigation acceptance until a fresh active-window interaction proves
it.

## Latest Host014 failure and visible normal Home checkpoint — 22 October 2026

At `2026-10-22T09:46:50.373775Z`, the Host014 executable passed the deliberately
broken-backend failure-path check. The inactive window showed the short graphics
renderer error and readable native **Try Again** and **Open Runtime Log**
controls on the semantic light background. The engine process check for PID
8569 returned exit 1, the session file was removed, and the original sampler
symbol diagnostic and startup-fatal evidence remained in the runtime log. No
software-rendering fallback was added. The verdict is
`host013-startup-failure-qa-20261022/parent-host014-failure-verdict.json`, with
the actual capture at `parent-host014-failure-current.jpeg`. This proves the
Host014 failure UI and teardown path for the isolated broken backend; it does
not prove normal guest presentation.

At `2026-10-22T09:47:29.874416Z`, a separate reboot of the Host013 normal
instance produced a visible, clean Home checkpoint. The session used epoch
`863F6BD5-78AE-476B-9C35-47955A2442A0`, engine PID 8343 and boot ID
`cbfef450-4baa-4ed1-a8b6-9ceb9377e763`; keep this session separate from the
native blur probe's epoch beginning `8E42`. The actual IOSurface presentation
checkpoint reported CPU pixel copies 0, received 168, presented 298, errors 0,
and `windowOcclusionVisible: true`. The screenshot showed the Home wallpaper,
four installed app icons, search and the Home dock; the still image after the
transition had no duplicate icons. Evidence is
`final44-gpu0028-final-raster-state-probe-20261022/parent-visible-host013-verdict.json`
and `parent-visible-idle-after-transition.jpeg`.

The transitional ghost image is retained as separate evidence and does not
establish animation smoothness. The presentation counters are checkpoint
counters, not a 240 FPS benchmark. Normal-blur SystemUI acceptance, the
900-second stability gate and full GPU rollout acceptance remain open. The
keyboard focus/FKA limitation also remains unchanged: no successful Tab focus
transition was observed.

## GPU0029 minimal GL-error probe — 22 October 2026

GPU0029 ran the minimal native Host GPU GL-error candidate on session epoch
`607D207C-13A8-4F9C-B906-8574514E99BE`, engine PID `10369` and boot ID
`7bb653fb-8273-4ba7-9447-4fc98da5e53b`. The binding stayed on the same
device/session/boot. The targeted `radius51_colorSource/Kawase` test produced
one failure, zero skips and a duration of **542 ms** because the final sample
remained a sharp red/green edge (`255,0,0` and `0,255,0`) instead of satisfying
the mixed-edge assertion. This is a correctness observation, not a
performance result.

The bounded GL-error trace reported `before=0x0` and `after=0x0`. The run kept
the older state, raster and pixel/VBO readback probes disabled; the minimal
candidate used only the GL-error and shader-trace guards and did not add CPU
readback, per-frame CPU copies or software rendering. The guest probe was
removed after the test. Evidence is retained under
`final44-gpu0029-final-gl-error-probe-20261022/parent-radius51-final-gl-error/`,
especially `binding-verdict.json`, `result.xml`, `stdout.txt` and
`engine-test-window.log`.

The prepared artifact passed its offline `dlopen(RTLD_NOW | RTLD_LOCAL)` and
codesign/system-integrity checks. Its Host GPU backend SHA-256 is
`87a74fb27e2b3ca74360e68ebbd03285dfc7861b9fbcf7b32f5c7b7d4044785b`; the
unchanged guest system image and managed-system manifest are
`46f0f791bd294f9dd94a813d00a377cc594381bd3ef342e6c1fe46f42f00bcd3` and
`52aaab84e8b47ae904dab8faa971b125d7f460016dd32decd946716437473b6a`.
These are artifact-integrity results and do not establish a runtime fix.

The parent issued native Stop at approximately `09:57` UTC. The clean-stop
verdict at `2026-10-22T09:58:18.211072Z` confirms engine PID `10369` absent,
the session removed, and the canonical devices store unchanged at SHA-256
`e5569f8c410de4650aac76780627caedbf795f5b0530563c0350fa9fd36d72d1`.
Evidence is `final44-gpu0029-final-gl-error-probe-20261022/parent-clean-stop-verdict.json`.
GPU0029 changed no production path and does not establish a root cause, a blur
fix, a 900-second stability pass or a 240 FPS result.

## GPU0030 ANGLE/Metal encoder probe — 22 October 2026

GPU0030 ran the isolated ANGLE/Metal encoder-probe candidate on session epoch
`F235E12B-2A31-4AE2-A00C-C56E794B0F00`, engine PID `14164` and boot ID
`86080f5d-226f-41a1-ad87-39d6a965c730`. The binding remained stable on the same
device, session and boot. The targeted
`HostGpuGanesh/BlurDiagnosticTest.radius51_colorSource/Kawase` test produced one
failure, zero skips and a duration of **352 ms**: the final sample stayed a
sharp red/green edge (`255,0,0` and `0,255,0`) instead of satisfying the
mixed-edge assertion. This is a bounded correctness probe, not a performance
result. The run did not request software rendering, did not add CPU readback,
and removed the guest probe after the test.

`runtime-angle-images.txt` proves that the expected ANGLE runtime images were
mapped, including `lib64/gles_angle/libEGL.dylib`,
`lib64/gles_angle/libGLESv2.dylib` and `lib64/libgfxstream_backend.dylib`.
That proves the selected 0030 ANGLE libraries were loaded; it does **not** prove
which Metal command encoder was active. No encoder-identity line was emitted
by `engine-test-window.log`, and the selected unified-log artifact
`metal-unified-log.ndjson` contains `count: 0`. The guest log's renderer
description (`ANGLE Metal Renderer: Apple M3 Pro`) is only a requested/runtime
description and is not an encoder-identity acceptance result.

The current source-level diagnosis for the missing probe telemetry is that the
release ANGLE `common/debug.cpp` path leaves `ShouldCreateLogMessage` false
when TRACE/ASSERTS are unavailable, so WARN output is discarded. GPU0031 is
addressing this with direct stderr output and separate actual-active versus
requested-renderer descriptions. This diagnosis and the 0030 library mapping
must not be reported as proof of active encoder identity. The complete fixture
and raw artifacts remain under
`final44-gpu0030-angle-metal-encoder-probe-20261022/parent-radius51-metal-encoder/`.

The parent issued native Stop after the probe. The clean-stop verdict at
`2026-10-22T10:14:46.981955Z` confirms engine PID `14164` absent, the session
removed and the canonical devices store unchanged at SHA-256
`e5569f8c410de4650aac76780627caedbf795f5b0530563c0350fa9fd36d72d1`.
Evidence is `final44-gpu0030-angle-metal-encoder-probe-20261022/parent-clean-stop-verdict.json`.

A separate Host014 normal-window capture at
`2026-10-22T10:14:29.355380Z` is explicitly **not accepted** as normal guest
presentation. The screenshot showed a black Android canvas with an inactive
window; the presentation metrics reported 85 received, 0 presented, 85 frames
skipped for occlusion and 0 CPU pixel copies. The window was application-visible
but `occlusionVisible: false`, so this capture cannot establish a normal frame
or animation result. Evidence is
`final44-gpu0030-angle-metal-encoder-probe-20261022/parent-host014-normal-unverified.json`
and `parent-host014-normal-current.jpeg`. It does not replace or weaken the
separate Host014 broken-backend failure-path pass documented above.

GPU0030 changed no production path and does not establish encoder identity, a
blur fix, normal presentation, a 900-second stability pass or a 240 FPS result.

## GPU0031 active render-pass descriptor probe — 22 October 2026

GPU0031 ran the sealed ANGLE/Metal active-descriptor candidate on session epoch
`C0B18B28-5953-4D72-B28C-573B204023BD`, engine PID `16231` and boot ID
`1a3b04a8-1502-4c4c-95a1-d5a21d1020a4`. The fixture binding stayed stable.
This run used the old sealed fixture manifest SHA-256
`d7203afcce86d36b43b1cab043dab330c2026affdec33212671c2cffdf23df59`; it is
not the newer null-safe `280377` candidate. The positive control was armed,
software rendering was not requested, and the guest probe was removed after
the test.

The targeted
`HostGpuGanesh/BlurDiagnosticTest.radius51_colorSource/Kawase` test still
produced one failure, zero skips and a duration of **217 ms**. The final sample
remained a sharp red/green edge (`255,0,0` and `0,255,0`) instead of satisfying
the mixed-edge assertion. This remains a bounded correctness failure, not a
performance result. The test process was PID `2340`; its binding and XML
verdict are in `parent-radius51-metal-active-encoder/`.

The direct probe output captured ten render-pass transition rows. On every
valid `after` row, the active descriptor matched the requested descriptor:
native descriptor `0x781d78ef80`, wrapper `0x781783e900`, size `160x90`,
format `0x46`, one sample, and the color/texture/pass checks all set. The
`before` rows during restart correctly showed no active attachment. The
`encoder` field itself remained `0x0`; the verdict treats a nil native encoder
pointer with a valid deferred wrapper/native descriptor as the normal deferred
state, not as an error.

This is only a render-pass transition observation. The verdict explicitly has
`final_draw_checkpoint_observed: false`, so it does not conclusively prove
which attachment was used by the final draw and cannot exclude a wrong final
attachment. It therefore does not establish a final Metal encoder identity, an
end-to-end blur fix or production readiness. Evidence is
`final44-gpu0031-angle-metal-active-encoder-probe-20261022/parent-radius51-metal-active-encoder/encoder-lines.txt`,
`encoder-verdict.json`, `binding-verdict.json`, `result.xml` and `stdout.txt`.

The parent issued native Stop after the probe. The clean-stop verdict at
`2026-10-22T10:26:38.702667Z` confirms engine PID `16231` absent, the session
removed and the canonical devices store unchanged at SHA-256
`e5569f8c410de4650aac76780627caedbf795f5b0530563c0350fa9fd36d72d1`.
Evidence is `final44-gpu0031-angle-metal-active-encoder-probe-20261022/parent-clean-stop-verdict.json`.

GPU0031 changed no production path and does not establish final attachment
correctness, a blur fix, a 900-second stability pass or a 240 FPS result.

## GPU0032 indexed final-draw fragment-binding retry — 22 October 2026

GPU0032 retried the sealed ANGLE/Metal fragment-binding candidate on session
epoch `0969115C-820E-46AD-B88B-248E3D800D19`, engine PID `20673` and boot ID
`36700617-b496-4e4b-a7f9-d6a7e4806b12`. The fixture remained on the Host GPU
path and did not request software rendering. The retry targeted
`HostGpuGanesh/BlurDiagnosticTest.radius51_colorSource/Kawase` and completed
one test with one failure, zero skips and a duration of **233 ms**. The final
sample remained a sharp red/green edge (`255,0,0` and `0,255,0`), so the
mixed-edge assertion still failed. This is a bounded correctness failure, not
a performance result.

The retry's final-draw checkpoint was observed. The encoder probe recorded
`first=0`, `count=6`, `mode=4` and an active `160x90` attachment whose native
descriptor was `0x7b55f0a080`. The paired fragment probe recorded an indexed
draw with six indices, index-buffer offset `96`, a set pipeline
(`pipeline_set=1`), and fragment texture native handle `0x7b54ed6f80`, which
was distinct from the active attachment. The diagnostic line also reports
`encoder=0x0` with `encoder_valid=1`; that observed deferred state is retained
as evidence and is not an encoder-identity acceptance result.

The binding replay budget was exhausted before the test. Program/texture/queue
replay, the final texture dimensions and the GL-to-native view mapping remain
unobserved; this checkpoint therefore does not establish full binding-chain
acceptance. The first attempt in
`final44-gpu0032-angle-metal-final-draw-fragment-binding-20261022/parent-radius51-metal-fragment-binding/`
ended with exit status `255` without XML because setup was incomplete. It is
separate from the completed retry assertion failure and is not a pixel result.

The retry's reported PID `5110` is the outer shell wrapper, not the native
test executable. A tightly bounded logcat window associates native PID `5112`
with the test start, but no shell-exec PID proof exists. Do not cite either
value as a verified native executable identity. Evidence for the completed
retry is retained under
`final44-gpu0032-angle-metal-final-draw-fragment-binding-20261022/parent-radius51-metal-fragment-binding-retry/`,
including `metal-draw-verdict.json`, `metal-draw-lines.txt`,
`binding-verdict.json`, `result.xml` and `pid-identity-clarification.json`.

A separate candidate-only native preflight recorded five passing repeat runs
for its own `GL_TRIANGLE_STRIP` array controls (`first=0`/`first=21`, flat and
smooth). It verified Apple M3 Pro ANGLE Metal hardware, no observed software
renderer and no `glFinish` call, but those array controls do not exercise the
indexed final-draw path under investigation and are not a production-runtime
verdict. The preflight evidence is under
`E/native-first21-flat-repro-20261022/gpu0032-native-preflight-20261022/`.

The parent issued native Stop after the retry. The clean-stop verdict at
`2026-10-22T10:48:41.727631Z` confirms engine PID `20673` absent, the session
removed and the canonical devices store unchanged at SHA-256
`e5569f8c410de4650aac76780627caedbf795f5b0530563c0350fa9fd36d72d1`.
GPU0032 changed no production path and does not establish a blur fix, normal
SystemUI blur acceptance, GL-to-native binding completeness, a 900-second
Host GPU stability pass or a 240 FPS result.

## GPU0033 first startup disk-space rejection — 22 October 2026

The first GPU0033 startup attempt stopped before the native case. The startup
clarification at `2026-10-22T11:04:52.403314Z` records
`not_run_startup_disk_failure`, with **9,783.29 MB available** against
**9,830.40 MB required**. The existing boot loop was terminated before a guest
probe was created. This attempt therefore has no native test, XML result or
pixel assertion, and must not be reported as a Host GPU or blur failure. The
receipt is
`final44-gpu0033-angle-metal-fragment-binding-dimension-filter-20261022/parent-radius51-metal-targeted-binding/startup-failure-clarification.json`.

The captured startup-failure screenshot also exposed a host UX issue: the
disk-space failure currently places an overlong raw runtime header directly in
the canvas/banner. Keep the detailed diagnostic in Runtime Log and replace the
canvas copy later with a short actionable storage message and a path to the
relevant recovery surface. This is a queued host-copy fix; no host source or
build change was made in this documentation update. Evidence is
`final44-gpu0033-angle-metal-fragment-binding-dimension-filter-20261022/parent-startup-disk-failure.jpeg`.

The storage recovery was bounded to completed, reproducible Swift build
outputs. The cleanup receipts cover host module/index caches and rebuildable
objects/modules/test products/dSYM, while the temporary-cache receipt records
`635,568,128` reclaimed free bytes. App bundles, executables, source/head
archives, test logs and receipts, guest data, and ANGLE build trees were
preserved. Receipts are
`cloud/completed-host-module-index-cache-cleanup-20261022.json`,
`cloud/completed-host-rebuildable-object-cleanup-20261022.json` and
`cloud/completed-tmp-host-module-index-cache-cleanup-20261022.json`.

The separate candidate-only active-flat producer preflight passed after three
same-context warmups. Its `glDrawArrays(GL_TRIANGLE_STRIP,0,4)` producer
reached the observed indexed allocator offsets `0`, `24`, `48`, `72` and
`96`; it verified the Host ANGLE/Metal path, observed no software renderer and
did not call `glFinish`. It used no manual EBO or `glDrawElements`. This is a
native candidate preflight only and does not establish production VM, ADB, GUI,
source or final-pixel behavior. Evidence is under
`E/native-first21-flat-repro-20261022/active-flat-arrays-warmup-20261022/`.

The initial-startup entry above remains separate from the later filtered retry
and native preflight. The completed retry is recorded below; neither result is
promoted to a GPU0033 production verdict.

## GPU0033 filtered fragment-binding retry — 22 October 2026

The later GPU0033 retry completed on session epoch
`20CD9391-B8D4-4CC8-97CE-426F7F56CF31`, engine PID `24481`, boot ID
`5d5959ab-13b0-4dc9-8a29-309107587e3a` and native test PID `3502`. It kept the
Host GPU path and did not request software rendering. The targeted
`HostGpuGanesh/BlurDiagnosticTest.radius51_colorSource/Kawase` case completed
one test with one failure, zero skips and a duration of **211 ms**. The edge
remained unmixed (`255,0,0` and `0,255,0`), so this is still a bounded blur
correctness failure rather than a performance or stability result.

This retry observed the targeted binding chain. The final source GL texture
was `0x121`, mapped to native sampling view `0x7b5bd7fc00` at `40x23`; the
queue event recorded a cache miss followed by deferred replay using the same
native view. The final attachment was native `0x7b5bd7d900` at `160x90`,
distinct from the sampled view, and the pipeline was set. The converted
indexed draw generated exactly `[23, 21, 22, 24, 23, 22]` at index-buffer
offset `96`; the final draw checkpoint recorded `first=0`, `count=6` and
`mode=4`. These are candidate diagnostic observations, not a production
rendering fix or final shader/vertex-buffer correctness proof.

The retry recorded no CPU pixel copy and no software-rendering fallback. It
does not establish a 900-second Host GPU stability result or an FPS result.
Evidence is retained under
`final44-gpu0033-angle-metal-fragment-binding-dimension-filter-20261022/parent-radius51-metal-targeted-binding-retry/`,
including `targeted-metal-verdict.json`, `targeted-metal-lines.txt`,
`binding-verdict.json`, `result.xml` and `engine-test-window.log`.

The first clean-stop check at `2026-10-22T11:11:15.847319Z` correctly found
engine PID `24481` and its session still present. After the parent issued the
native quit/stop confirmation, the final verdict at
`2026-10-22T11:13:41.042399Z` confirmed PID `24481` absent and the session
removed. A subsequent GUI QA action opened a secondary epoch with engine PID
`25998`; that process was also stopped and confirmed absent. The receipt
explicitly classifies this as parent QA activity, not a spontaneous crash or
restart, and keeps the retry evidence bound to epoch
`20CD9391-B8D4-4CC8-97CE-426F7F56CF31`. The canonical devices store remained
unchanged at SHA-256
`e5569f8c410de4650aac76780627caedbf795f5b0530563c0350fa9fd36d72d1`.
Evidence is `parent-clean-stop-first-check.json` and
`parent-clean-stop-verdict.json` in the GPU0033 fixture root.

The separate active-flat producer preflight still passes at offset `96` after
three same-context warmups, but it remains a native candidate fixture only;
it does not change this retry's failed blur assertion. An additional bounded
cleanup removed only generated Python dependencies from completed finalhost006
through finalhost010 temporary source copies, reclaiming `392,130,560` bytes.
Implementation source, `head.tar`, logs/receipts, top-level executables,
application bundles, guest images and guest data were preserved. Evidence is
`cloud/completed-old-host-generated-python-cleanup-20261022.json`.

GPU0033 changed no production path and does not establish a blur fix, normal
SystemUI blur acceptance, 900-second stability, a 240 FPS result or complete
runtime readiness.

## GPU0034 setup-range A/B actual result — 22 October 2026

The prepared `MeoMeo Shader QA 34` fixture was run as a bounded Host GPU
setup-range A/B on session epoch
`8F1655C2-D06E-4046-B366-BE51DB9EEF97`, boot ID
`27e06b27-d5c4-45da-a97e-d9136f7a3f6a`, engine PID `27056` and native test
PID `3672`. The run used the Host GPU path and did not request software
rendering. The targeted
`HostGpuGanesh/BlurDiagnosticTest.radius51_colorSource/Kawase` case ran once
and failed in `0.222` seconds with one failure and zero skips: the red/green
edge remained unmixed (`left=255,0,0`, `right=0,255,0`). The original
vertex setup-range change alone therefore did not repair the blur correctness
failure and is not promoted to the production path.

The diagnostic binding log recorded the requested and active 160x90 target and
the final-draw/fragment-probe checkpoints, but this A/B did not produce an
accepted exact MSL result or the required native vertex-buffer/layout and
pipeline write-mask observations. It consequently establishes no blur fix,
normal SystemUI blur acceptance, 900-second stability, 240 FPS result or
production readiness. The guest probe was removed after the test and no probe
process remained. Evidence is under
`final44-gpu0034-angle-metal-original-setup-range-20261022/parent-radius51-original-setup-range-ab/`,
including `binding-verdict.json`, `result.xml`, `stdout.txt` and
`engine-test-window.log`.

Native quit and stop were confirmed at
`2026-10-22T11:19:27.036169Z`: engine PID `27056` was absent, the session
was removed, and the canonical devices store was unchanged at SHA-256
`e5569f8c410de4650aac76780627caedbf795f5b0530563c0350fa9fd36d72d1`.
Evidence is `parent-clean-stop-verdict.json` in the GPU0034 fixture root.

## GPU0035 final-MSL/native-state diagnostic actual result — 22 October 2026

GPU0035 was run from the GPU0033 baseline as a bounded Host GPU diagnostic on
session epoch `6FC28954-38B2-42D6-95D6-FAC16EE1BE86`, boot ID
`88d7cff1-57b9-4215-98ed-2791903fbc3e`, engine PID `30817` and native test
PID `3661`. Software rendering was not requested. The targeted
`HostGpuGanesh/BlurDiagnosticTest.radius51_colorSource/Kawase` case ran once
and failed in `0.211` seconds with one failure and zero skips; the red/green
edge remained unmixed (`left=255,0,0`, `right=0,255,0`). GPU0035 therefore
does not establish a blur fix or a production-path change.

The final diagnostic captured the emitted ANGLE Metal shader text in
`final-vertex.metal` (7,190 bytes, SHA-256
`b9e80f069cb4b96f640a88577ca1ede99ce4f23e6b6c71df2583ddc5cd1cfdfc`) and
`final-fragment.metal` (4,218 bytes, SHA-256
`5d829b710e629651ee337f33340fd4bcae1f12d87d204c7a6ee08150daff046e`).
At the filtered final draw, the cached native state observed a full
160x90 viewport and scissor, cull `0`, color write mask `0xf`, and blending
disabled. The vertex attributes were observed from the active native buffers:
position/color shared a 20-byte stride with color at offset `8`, and the
local-coordinate attribute used an 8-byte stride. These are bounded diagnostic
observations of the candidate path, not proof of the production RenderEngine
path.

The driver uniform payload included a 112-byte slot-17 block, but the logging
helper emits only a 64-byte prefix, leaving the final 48 bytes unobserved. The
full-payload FNV-1a 64 value for slot 17 was
`0xf73dd5215b2e4c94`; the complete 64-byte slot-19 payload was
`0xa3534bc1b9c5441e`. Both values exactly match the native PASS first-21
fixture in `gpu0035-limit8.stderr.log`. This weakens the packed-uniform
mismatch hypothesis, but it is not raw-byte proof of the missing 48-byte tail
or proof against a hash collision, and it does not establish the runtime
`negFlipXY` or coverage values. The preflight receipt at
`E/native-first21-flat-repro-20261022/gpu0035-native-preflight-20261022/`
reports all 24 independent native checks passing, including exact MSL
capture, target native state, full scissor, vertex attributes and MSL
semantics. That is a separate native EGL/GLES positive control: it did not
boot Android, use ADB or exercise the VM/production RenderEngine, and it does
not convert the GPU0035 runtime failure into an acceptance result.

The bounded native bias follow-up kept this evidence separate from the Android
VM. The active-flat biased-MSL variant and the direct-sample variant each
passed all five repeats with the same two edge pixels
`[130,126,0,255]` and `[126,130,0,255]`; the producer fragment probe
continued to observe the indexed `first=21`, offset `96` path. This does
not demonstrate a generic Metal bias bug, and neither variant is a production
repair. Evidence is
`E/native-first21-flat-repro-20261022/gpu0035-bias-native-preflight-20261022/gpu0035-bias-ab-summary.json`,
`gpu0035-bias-native-preflight-receipt.json` and
`gpu0035-direct-bias-native-preflight-receipt.json`. The uniform comparison
receipt is
`parent-uniform-positive-control-comparison.json` in the GPU0035 runtime
diagnostic directory.

The separate `parent-host014-post-probe.jpeg` shows the guest Home visible
while the window was inactive with a reported `0 FPS`; it is not an active,
unoccluded presentation acceptance. Native quit and stop were confirmed at
`2026-10-22T11:41:32.764209Z`: engine PID `30817` was absent, the session
was removed, and the canonical devices store was unchanged at SHA-256
`e5569f8c410de4650aac76780627caedbf795f5b0530563c0350fa9fd36d72d1`.
Evidence is under
`final44-gpu0035-angle-metal-final-msl-vertex-diagnostic-20261022/parent-radius51-final-msl-native-state/`,
including `binding-verdict.json`, `result.xml`, `engine-test-window.log`,
the two extracted MSL files and `parent-clean-stop-verdict.json`.

This bounded run has no 900-second stability, 240 FPS, normal presentation,
Root, Play Store, Play Integrity or full-game acceptance result.

## Remaining acceptance queue after GPU0035 final-MSL diagnostic

- Preserve the GPU0033 filtered retry as a bounded failed-correctness result;
  keep the startup disk-space rejection separate from its completed native
  pixel failure. The retry observed the targeted binding chain but still failed
  the red/green mixing assertion and has no 900-second acceptance.
- Preserve the GPU0032/0033 isolated probe evidence separately from the
  production path. GPU0033 observed the targeted source-texture to native-view
  replay and final draw, while native vertex contents and exact MSL/pipeline
  identity remain unresolved; preserve the observed deferred nil-encoder state.
- Preserve GPU0035 as a bounded failed-correctness diagnostic. Its exact MSL,
  native state and vertex-buffer observations are now recorded, but the
  red/green mixing assertion still fails and no production path may be
  promoted from this result.
- Treat the matching slot-17 full-payload and slot-19 FNV-1a values as
  bounded supporting evidence, not as raw-tail proof. Prioritize the next
  discriminator on the constant opaque final fragment and actual replay state;
  do not make the remaining 48-byte uniform tail or a generic bias bug the
  sole mismatch hypothesis. The native bias A/B remains a positive control
  only.
- Run GPU0036's exact final-magenta diagnostic with the default left OFF,
  owned by `gpu_setup_range`; do not promote it or start a long stability
  gate from its result.
- Run GPU0037's read-only actual-replay plus readPixels target probe in
  parallel, owned by `gpu027`. Keep both probes separate from VM/production
  acceptance until their evidence is reviewed.
- Replace the disk-startup canvas/banner raw-header dump with short,
  actionable storage copy and a Runtime Log/recovery link; validate the normal,
  failure and keyboard-focus states after the host copy is implemented.
- Identify and repair the final-blur correctness failure without enabling
  software rendering or reintroducing CPU readback into the production path.
- Re-run normal-blur SystemUI acceptance and the 900-second Host GPU stability
  gate on the repaired candidate.
- Re-run Host014 normal presentation with an active, unoccluded window and
  accept it only after a real guest frame is visible; the black occluded capture
  above is not a normal-rendering result.
- Capture a normal active-window transition and measure animation smoothness;
  the visible Home checkpoint alone does not prove it.
- Establish an actual keyboard-focus and FKA result, including a successful
  Tab focus transition; the bounded key-down/key-up export remains separate.
- Recheck the integrated Root, Play Store and device-attestation path in one
  normal guest session. Existing Play Store sign-in/attestation evidence is
  still incomplete.
- Run a real frame-rate benchmark before making any 240 FPS claim; presentation
  counters from a checkpoint are not an FPS measurement.

## Checkpoint — 22 October 2026, 13:20 UTC

This checkpoint supersedes earlier scheduling statements, not their historical
observations. The canonical D53 instance was observed running during the later
diagnostics. Its activation was not attributed to an agent action. Owned QA
shutdowns left its engine alive and its device-store hash unchanged at
`648de37c49a177737d2e20dc8fc0d44f7c2f0ee66aa0c1fc7f92476f6f5d4a20`.
Do not stop it or install a candidate over it to complete a diagnostic gate.

- GPU0036's exact-magenta input rewrite was observed, but the native pixel
  assertion still failed. The log contains pre-override MSL; it does not prove
  which rewritten shader was actually compiled into the final Metal pipeline.
- GPU0037 observed the actual final Metal draw into native texture
  `0x74a4ef6f80`, while later readbacks used `0x74a4c0e080` and another
  framebuffer implementation. Different native pointers alone do not establish
  different backing storage. Parent/view/IOSurface identity must be checked
  before choosing a repair. Its single native correctness case failed.
- GPU0038 passed five native Metal positive controls, but the Android case
  timed out without XML. Its new logger inspected an old non-owning render
  target pointer during cache replacement; the sampled stack entered
  `std::weak_ptr::lock` from that logger. Treat this as an incomplete diagnostic
  with a probe-lifetime defect, not a production pixel assertion. QA38 stopped
  and its engine/session were verified absent. GPU0038r1 removes the old-pointer
  dereference; its runtime result was pending at this checkpoint.
- Host015's early storage failure was inspected in a real native window.
  The short message identified the 4 GB request and recommended 8 GB or more.
  Retry returned the same early rejection, with no runtime instance, AVD home
  or session created. Tab did not establish an AX focus transition, so keyboard
  and Full Keyboard Access acceptance remain open. Evidence and limits are in
  `Host015StorageFailureQA-20261022.md`.
- The RAM contract now rejects values below 1024 MB instead of accepting
  512 MB and silently writing 1024 MB to AVD configuration. Accepted memory
  values are written unchanged. The focused identity/runtime group passed
  34 tests, including a 1536 MB AVD fixture and both lower/upper error bounds.
  This is a source/test result; a packaged runtime rollout is separate.
- Physical byte-range inspection of the complete b629 system image verified
  the baked, platform-signed Home 0.9.4 and Root 0.5.8 APKs. The corresponding
  image-membership receipt is retained in the separate private QA archive
  (SHA-256 `2bbe49478895e679e94f59c94c140bfdec96fa151e0abf458728241544cdbdda`),
  not in this source checkout. This proves those APK memberships, not an
  image-wide package inventory or a Play Integrity verdict.

Still required: a real blur repair; all eight strict native blur cases;
normal-blur SystemUI visual acceptance; at least 900 seconds of stable visible
Host GPU workload; integrated Root/Store checks on the final image; orientation
metadata and matching display/input transforms; and the remaining accessibility,
keyboard, IME, simultaneous-input and animation checks. A normal Home frame,
an offline native positive control or a build exit code cannot replace them.

## Checkpoint — 22 October 2026, 14:17 UTC

GPU0038r1 observed a render target being reset and assigned new native texture
storage while the final draw still used the previous Metal render-pass view.
GPU0039 adds attachment-generation tracking and refreshes the render pass after
texture synchronization when its attachment changes. It preserves Host GPU
and the IOSurface production path. The repair passed all eight strict native
blur cases on the earlier diagnostic image and on the complete b629 image;
the latest metrics-enabled b629 run recorded eight passes, zero failures and
zero skips in 481 ms. See the GPU0039 runtime verdict and final b629
composition receipts under `NativeRuntime/AndroidEngine/patches/`.

The disposable integrated instance contains the b629 image, GPU0039 and
Host016, with a 240 FPS guest target. Actual Home and Quick Settings screenshots
were captured with normal blur enabled. An authenticated separate IOSurface
snapshot also showed Quick Settings. These captures establish rendered guest
and transport output; they do not establish visible Mac-window presentation.
The volume-labelled snapshot in this phase shows Quick Settings without the
volume overlay, so volume acceptance remains open.

Root and Play Store were checked together on this integrated instance. An
ordinary untrusted probe received a native consent dialog. Allow once returned
UID 0 and read its own 32-byte native canary; the next Deny returned exit 125
without attempting the memory read. Android-only reboot preserved the engine
identity. The immediate boot-completed query did not yet find the root consent
service; a later query found its foreground watcher before Root Manager was
opened. The resumed post-reboot canary and Store sign-in checks passed, and a
further visual recheck captured the actual native consent dialog. These are
own-app memory and Store sign-in results, not account/download, arbitrary
process memory or Play Integrity acceptance. The earlier wrong-probe phase is
retained separately as partial evidence. See
`final-b629-root-store-acceptance-runtime-verdict.json`.

The first long-workload invocation stopped at preflight because the runner
looked only in the canonical instance directory. It executed no workload.
The runner now accepts an explicit fixture app bundle while retaining exact
executable, PID, start-time, hash, session and guest-boot fences. Its self-test
and 16 offline unit tests passed. The retry is running eight 120-second
asynchronous GPU workloads, with separate host metrics and process observations.
It has no completed long-run verdict at this checkpoint. AppKit currently
reports the test window as occluded and its valid presented-frame counter is
zero. Do not count this as the required visible 900-second gate or a 240 FPS
result. The actual built-in display reports 120 Hz.

Host016's packaged 512 MB failure state was inspected separately and rejected
before VM creation. Its RAM source/test contract now matches the 1024 MB
minimum. Full Keyboard Access remains unverified. The canonical D53 engine was
later observed stopped, with graceful shutdown lines ending at 13:47:38 UTC;
the trigger was not attributed. This supersedes the earlier running-state
checkpoint only. Its devices-store hash remained unchanged. The final candidate
has not been installed over the canonical instance.

The remaining gates include stable visible presentation, the completed long
GPU workload, configuration/accessibility surfaces, real keyboard/IME and
simultaneous input checks, and the known orientation-metadata/display-input
gap. Source plans and offline tests do not close those runtime gates.

### Long-workload reader failure — 14:18 UTC

The metrics-enabled retry did not complete its first measurement. This image
keeps production adbd at UID 2000, while PerformanceProbe v5 is deliberately
non-debuggable. The runner selected `run-as`, whose output reported “package
not debuggable” despite `exec-out` returning zero, and eventually hit its poll
deadline. Keep this as an incomplete measurement-reader result, not a GPU
correctness failure or a completed 960-second pass. The engine/session stayed
constant in the separate observer; presentation remained occluded and no
positive presented frame was recorded. A result-only export from the owned
non-debuggable probe is being implemented without widening adbd/root policy.


## Checkpoint — 23 October 2026, density and safe viewport

Home 0.9.10 (2026102214) was built with the image's platform certificate and
installed into the disposable b629 / GPU0039 fixture. Actual captures cover
light and dark appearance, density 120, density 640 at 1600×900, a paired
2560×1440 profile, and density 640 with font scale 2. At the 400×225dp logical
viewport, the native Home scroll reaches the full dock; content leaving the
viewport clips below the status-bar inset. The Settings label still wraps
awkwardly at font scale 2. The matrix's automatic accessibility findings are
retained separately from the manual image review; screenshots do not close
VoiceOver, TalkBack, keyboard, or all touch-target gates.

A bottom-edge swipe initially appeared not to scroll Home. Instrumented input
showed that the gesture never reached the app because Android's gestural
navigation overlay remained enabled despite the hidden navigation bar. The
host now verifies physical navigation mode and selects the existing AOSP
three-button overlay when needed, while retaining the hidden guest bar and
physical host controls. The migration was applied to the disposable fixture:
mode changed from 2 to 0, the bar stayed hidden, and display/font settings were
unchanged. This is separate from the source overlay's default for new images.

The full AOSP build c0107c44-30aa-4d68-b126-2845b26df2c1 completed with exit 0
on 22 October at 17:49 UTC. Its frozen source is 8a97e94, with Home 0.9.10,
Root 0.5.8, physical navigation defaults, and compact SystemUI header resources.
This image has not booted locally. The dated Quick Settings captures still
belong to b629; they do not validate or disprove the new SystemUI overlay.
Native QS scrolling, footer stability and accessibility scroll actions must
be checked on the new image before further layout changes are justified.

Root 0.5.9 (2026102301) moves system/IME insets from the scrolling child onto
the ScrollView and clips content to that safe viewport. The previous Root
capture shows status-card text entering the status-icon region while scrolled.
The repaired platform-signed APK and its Home resource contract pass offline
validation. Actual scrolled, large-text and consent captures of this version
remain pending; the change does not alter root grant semantics.

Host019 was rebuilt from d162ce7 with a complete standalone Python runtime.
The launch-frame repair passes 20 geometry and 8 AppKit bridge tests. Separate
Host017 and Host019 no-system fixtures produced actual empty-state and native
Settings screenshots. Command-comma opened Settings in both. Tab did not
establish an AX focus transition, and edge-drag attempts did not yield a
measured resize; those checks remain unverified. A running guest and visible
long-workload proof are still required.

Local storage is the current runtime blocker. The owned QA guest was stopped
cleanly; no canonical instance, primary game data, or existing backup was
deleted. Old disposable QA data has been inventoried, but removal is awaiting
the user's answer because those instances could have acquired user data.
No software-rendering fallback was introduced.

### Follow-up: integrated Root image, font scale and GPU0040

The second full AOSP build, 02a7bff4-e06c-4856-8721-4d93b6130083, completed
with exit 0 at 18:09:55 UTC on 22 October. Its frozen guest source is 0bc4f5f
and includes Home 0.9.10 and Root 0.5.9. Boot and rendered acceptance remain
pending. The platform-signed standalone Root APK has the expected certificate
and passes the Home/Root resource contract.

Host source now persists font scale per device, accepts 0.85 through 2.0 without
clamping, applies it explicitly to Android user 0 through the instance's
private ADB endpoint at startup, and verifies readback before reporting ready.
Old profiles without the field default to 1.0. The old advanced config-only
value is deliberately not migrated. The native Display form uses a Picker.
Twenty-four focused font/profile/catalog tests passed; the display error-copy
follow-up passed fifteen identity tests. Actual Android startup/readback and
large-text rendering are separate pending checks.

The same offscreen EGL pbuffer probe was run against GPU0039 and GPU0040 on
Apple M3 Pro Metal. GPU0039 reproduced one red pixel where the depth/stencil
base-level-transition case expected green. GPU0040 passed all four cases,
including that transition, with zero GL errors. This establishes the bounded
native pixel repair, not Android composition, IOSurface presentation, a
900-second stability result, or gameplay performance. Neither run used a
software renderer. The final integrated guest and visible workload checks
remain required.

Host021 subsequently passed the actual no-system Display form check: native
font-menu keyboard selection saved 200%, persisted fontScale=2, and reopening
Settings retained 200%. Width-to-height Tab traversal selected the expected
field. Saving width 0 showed the revised error and did not change the persisted
1600-pixel width. Normal, menu, keyboard and error screenshots were captured.
This closes those host UI/profile checks only; it does not validate applying
font scale inside Android. The isolated apps quit with no Runtime, system image
or userdata created. The main instance was not changed.


### Follow-up: remove bottom-edge system navigation capture

The product must have neither a guest navigation indicator nor a hidden
Home/Overview gesture receiver at the bottom edge. The Home-only favorites
dock is a separate launcher surface and remains part of the product contract.

Host022, built from 3b5c82e, reconciles the exact AOSP navigation overlays at
new startup and verified managed-session recovery, before the display bridge.
It selects the known three-button overlay when a stale gestural RRO is active,
even if the scalar mode already resolves to zero, and verifies the result.
Eight focused policy tests passed. The macOS policy check passed for 27 host
Swift files. The complete signed manager and stopped disposable child were
updated with preserved UUID, nonce, device profile and authored icons. Neither
bundle was launched for this follow-up; the canonical app was not replaced.

The pinned Android 16 r4 Quickstep source still creates a swipe-up InputMonitor
in button mode when trackpad/assistant exceptions apply. Source 86a2413 adds a
guard immediately after disposing the previous monitor: if the framework
navigation bar is hidden, no new swipe-up monitor is installed. The guard is
independent of gesture mode. Overview IPC and key-driven Recents are unchanged.
The build helper pins the Launcher3 commit, source blob, before/after hashes,
and patch hash, applies with zero fuzz, and exports a source receipt.

Three focused Quickstep patch/idempotency tests, four rectangular-profile tests,
five compact-height SystemUI tests, shell syntax and Python compilation passed.
The first cloud attempt, 31bd853c-fb1c-45d1-b041-1ac864dea9de, stopped at the
revision check before Ninja because the helper confused the annotated r4 tag
object with its peeled commit. The actual source blob and file hash matched.
The corrected helper preserves both identities separately; the guard was not
weakened. Retry 6e35402b-9ced-4b3d-aa6f-2ac333677c1d completed with exit 0
at 19:09:22 UTC on 22 October, from immutable source 86a2413. Its terminal state
is succeeded_build_not_boot_verified. The applied patch receipt has the expected
source-after hash. Launcher3QuickStep passed compilation, R8, signing and product
installation; framework wallpaper, Home/Root resources and platform signatures
passed the build checks. Compiling is not proof of runtime input behavior.

The completed product was preserved on Azure with 97 source/destination hash
pairs verified and no hardlinks. Sixty-seven metadata files were retrieved to
local storage with matching tree hashes; large images and the Quickstep APK
remain remote. Independent DEX inspection of the preserved APK located the
actual initInputMonitor method. After disposeEventHandlers, it reads framework
resource 0x01110254 through Resources.getBoolean. The false branch jumps to
return-void before the assistant/trackpad tests and either monitor constructor.
The matching compiled framework resource is config_showNavigationBar=false.
The compiled-guard receipt passes all seven observations and binds APK SHA-256
226737ab48d68e86623f20d25ab5d1525c33e9a92a39bf77d0b43c1c7a90272c.
This verifies the built bytecode/resource combination, not a running guest.

Runtime acceptance remains open. Local storage is insufficient to retrieve
and boot the new full image. No old QA userdata was deleted without the pending
storage decision. The next run must verify the absence of the indicator and
bottom-edge task transitions from both Home and a foreground app; ordinary
in-app scrolling and actual host Back/Home/Recent must still work. ADB touch
swipes and physical trackpad events are separate gates. Source, compile and
resource checks do not substitute for those runtime observations.

## GPU-MODEL-001 — Preset and custom guest GPU models

- Requested: 23 October 2026, following the MuMu Device settings example.
- Status: **GPU UI/configuration implemented; Host024 old-engine runtime checks passed; final GPU0041 adapter linked and signed; final default and Custom guest component validation passed; Ultra and GUI integration remain open.**
- Host GPU remains the rendering backend. The new profile changes only the
  requested guest GLES renderer/vendor name; it does not select physical GPU
  hardware, alter capability limits, or override Vulkan properties.
- Device settings now offer Actual Host GPU, Low, Medium, High, Ultra and
  Custom, with 28 presets. Custom has a required model and optional vendor.
- The GPU-specific focused XCTest bundle passes 20 tests. The combined Host024
  focused run passes 36 tests: 8 GPU-profile, 8 graphics-policy, 4 runtime, 3
  managed-system-access, 8 navigation-policy, and 5 ADB-root tests. Actual
  isolated UI captures verify the menu, Medium persistence, Ultra model list,
  empty-Custom validation, keyboard entry/Tab focus, and Custom persistence.
  JSON readback changed only `gpuProfile` in configuration and preserved
  identity fields.
- The native render-control TU compiles and its shared production-helper probe
  passes. The final GPU0041 adapter link passes with the macOS 27 SDK, exact
  27-symbol export set, `dlsym`/RTLD_NOW loading, strict ad-hoc code-sign
  verification, `@loader_path` relocation, and no shared AEMU runtime. The
  final signed arm64 dylib is
  `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0041-guest-gpu-model-20261023/build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib`,
  SHA-256
  `ec156299faf5315b758bdb2effbf3012f20496ef662f9e274d5255213ea83437`.
  Its renderer-state adapter uses `gfxstream::host::AddressSpaceGraphicsContext`
  and carries the full GPL-2.0-only notice. The final artifact retains the
  source-backed GL-server and GLES translator layers recorded in
  `gl_lineage_audit` (`441b2321bbfb21e200ca49b61a488e7e7a4a85166de2a9dbb16b23e103c673dd`
  and
  `4b98891595fc771a9fbba92bf1d240eae32a8eca24ac35a6356633597c008075`). An
  isolated System0041 marker contains the signed final hash, but it is scoped
  to that disposable QA clone and is not a canonical product installation. The
  System0041 host SDK clone was staged only and never activated; the original
  host SDK/data remain untouched.
- A real default-profile baseline on a disposable APFS clone completed the
  30-second GLES workload with zero GL errors, 51 indexed extensions, eleven
  measured limits and complete EGL configuration. Host logs and loaded-library
  paths verified ANGLE Metal on M3 Pro. This does not validate a selected GPU
  model or long-duration stability.
- The superseded correct-ASG GPU0041 component pair is recorded at
  `direct-engine-qa/runs/angle-metal-20261023-053726-9c6c7c26` (30-second
  default) and `direct-engine-qa/runs/angle-metal-20261023-053849-68c3cd88`
  (120-second Ultra). The Ultra guest reported `Adreno (TM) 850` from
  `Qualcomm`; comparison passed with 51 indexed extensions, eleven limits,
  unchanged EGL configuration, zero GL errors, and clean exit. Those results
  belong to superseded revision `30f8c48`, whose GL server and GLES translator
  did not include the later retained layers; they do not accept the final
  `ec156299` artifact or Custom runtime.
- The first final-lineage attempt
  `direct-engine-qa/runs/angle-metal-20261023-054512-17904bdd` stopped before
  boot at the host storage guard. After storage recovery, the final default
  retry `direct-engine-qa/runs/angle-metal-20261023-054822-a82c996a` booted and
  completed its 30-second workload with zero GL errors and clean exit. The
  first final Custom attempt stopped at the same host storage guard before GPU
  initialization; after recovery, the normal 2 GiB guard allowed a Custom
  retry to start at 05:52:30. It completed 30 seconds with zero GL errors and
  clean exit, reporting `MeoMeo Custom GPU 2026` from `MeoMeo QA`. Comparison
  with the final default passed for all 51 extensions, eleven limits, and EGL
  configuration; the receipt is
  `qa/gpu-model-20261023/final0041-custom-comparison.json`. The final Ultra
  attempt started at 05:53:54 but stopped at the host storage guard when free
  space fell below 1 GiB; no GPU error was recorded and no Ultra result is
  accepted.
- Host024 revalidated the old GPU0039/b629 runtime after the authority-order
  fix. The guest reached Home with ADB UID 0 during the required system checks,
  reported `qemu.hw.mainkeys=1`, resolved navigation mode 0 with
  `config_showNavigationBar=false`, and reported the managed root broker
  enabled. Host Back, Home and Recent were observed through
  `topResumedActivity`, and the runtime stopped cleanly before the host app
  quit. The bounded record is
  `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/qa/gpu-model-20261023/host024-runtime-validation.json`.
  This validates the old engine's startup/navigation/root boundary; it does not
  validate a selected GPU profile or the new GPU0041 candidate.
- The associated Store capture shows only the unauthenticated sign-in page;
  no account login, download, or Play Integrity verdict was tested. Final
  direct in-guest GL validation for the remaining profiles, component-paired
  runs, Host GPU workload/stability, GUI integration, snapshot behavior,
  long-duration soak, and primary rollout remain open. VoiceOver/Full Keyboard
  Access and the observed grouped-label AX staleness/window reopening behavior
  also remain unaccepted.
- Detail: [GPU model profiles](GPUModelProfiles.md) and
  [native candidate](../NativeRuntime/AndroidEngine/patches/new0041-guest-gpu-model.md).


## Authorized storage recovery and GPU0041 follow-up — 23 October 2026

The user's explicit QA-data cleanup authorization supersedes the earlier
pending-approval storage blocker. Removed only 58 writable userdata/cache
qcow2 files in 32 old QA fixtures, reclaimed 36.27 GiB, and rehashed all 1,805
inventoried log/result/screenshot/configuration files unchanged. Canonical
D53, current F and direct-GPU data, raw seeds, keys, backups and packages were
preserved. Receipt: local `qa/authorized-cleanup-20261023/cleanup-receipt.json`.

Final GPU0041 Ultra now passed 120 seconds with `Adreno (TM) 850` / `Qualcomm`,
zero GL errors and clean exit. Empty-vendor Custom passed 30 seconds and kept
the real ANGLE/Apple vendor. Both comparisons preserved all 51 extensions,
eleven measured limits and EGL configuration. Those gates are no longer
pending. Native IOSurface/GUI integration and long-session stability remain
separate gates. See GPUModelProfiles.md for the exact runs and current clone
binding guard; no software renderer or canonical rollout was used.


Host025's independent fresh guest subsequently reached Running through normal
prepare, retaining the distribution guard. ADB UID 0, Store/GMS/Root package
availability and the selected Custom GLES strings were observed in one boot.
The in-guest workload completed the probe's capped 120-second duration with
zero GL errors and a passing comparison. Native Metal receive/present counters
remain zero while macOS reports the player occluded. Therefore live display,
control placement and long-session acceptance remain pending, not failed GPU
producer conclusions and not a reason to select software rendering.


Separate native IOSurface requests subsequently captured both splash and
active-workload frames at 1920 × 1080. This clears the producer/IPC diagnostic
gate only. Native Metal presentation and live control placement remain open.
The first QA session's later stop was the 900-second gRPC idle watchdog, not
an observed exit-status 11. Host025 was missing its packaged Python runtime,
so its RuntimeBridge and periodic keepalive never started. Packaging and
installation must reject that incomplete artifact; repair is in progress.


Host026 fixes the missing packaged runtime and is installed. Build and install
now share a standalone-Python/dependency validator; four focused tests passed,
and an actual Host025 install attempt was rejected without changing the
installed app. The independent QA boot now has a RuntimeBridge process,
nonzero IOSurface frame receipt and successful keepalives. Its twenty-minute
watchdog observation is in progress. Occluded-window presentation and live
control placement remain unaccepted.


### Completed follow-up evidence

Host026 completed six 120-second asynchronous GPU workloads in one epoch and
one player identity, with no wrapper/GL errors and unchanged GL/EGL capability
captures. The separate twenty-minute lifecycle observer had forty live samples
and forty successful keepalives with zero keepalive/RPC/fallback failures.
Seven visible samples span 180.08 seconds; native submission/presentation and
zero CPU-copy/staging bytes were observed in that interval. An actual Home
window and live overlay were captured; direct marker dragging, Right-arrow
nudge, inspector updates and persisted coordinates passed. Canvas-focused
Cmd-S exposed a separate command-routing issue. Host029 now publishes the
shared observable workspace with SwiftUI `focusedSceneObject` and observes
it through `FocusedObject` in the command menu. Actual keyboard checks passed
from both the live placement canvas and the editor, with persisted coordinate
readback after each shortcut. An empty trigger disabled Save and Done, and
Cmd-S retained the previously saved valid profile; Cancel restored it.
Host030 also clears the save-success message after a later draft edit; an
actual invalid-trigger rerun and the focused regression test passed. Sixteen
workspace/store tests passed. Cross-window catalog drop and full accessibility
acceptance remain open. These keyboard screenshots do not establish guest
presentation while the current window is reported occluded.

The Azure `6e35402b` export has been retrieved locally and hash verified
(32 selected files, 3,969,502,605 bytes). It is not yet boot verified and was not
used by the preceding integration run. The supported packager now preserves
and validates the complete Quickstep navigation provenance, including the
real patch receipt. Its composed GPU0041 candidate passed all 308 inventory
entries and offline preflight; the final backend remains byte-identical to
the observed GPU0041 library. Fresh-guest boot acceptance is next. No primary
guest system was replaced.

### Fresh 6e / Host030 runtime follow-up

A new UUID/store and fresh userdata booted the 6e guest with Host GPU. The
running engine loaded the exact GPU0041 backend and ANGLE Metal on Apple M3
Pro. Play Store reached its sign-in screen. With normal blur settings, an ADB
capture rendered the actual expanded Quick Settings surface. A bottom-edge
upward swipe left Store as the resumed app. These bounded observations do not
establish Store account/download behavior, all navigation gestures, game
compatibility, Play Integrity, or native presentation while macOS reports the
window occluded.

The first ordinary-app root request failed its automatic-consent gate: no
dialog appeared and the request timed out with exit 125. No memory read was
attempted. The host artifact still bundled Root 0.5.8 (2026102207), whereas
the image contains Root 0.5.9 (2026102301). An actual package-install check
returned `INSTALL_FAILED_VERSION_DOWNGRADE`. Source inspection places
consent-service activation after that rejected update, and boot continued
with an optional-refresh warning. Regenerating the current signed Root APK
and adding a stale-resource build gate are in progress; this fresh image's
root-consent acceptance remains open.

Host031 then regenerated both platform-signed APK resources and passed the
source-manifest/signature/resource build preflight. A real stale-Root build
attempt was rejected before assembly, and the current resource was restored
with its SHA-256 unchanged. Through normal host startup, the consent service
became foreground without opening Root Manager. An ordinary UID received the
automatic dialog, Allow once returned UID 0 and read its own matching 32-byte
canary, and the next request prompted again. Deny returned exit 125 with no
memory read. Store was launched and its process remained present in that boot.
No persistent grant was created.

An Android-only reboot then changed the guest boot ID while preserving the
engine PID and host session epoch. Before opening Root Manager, the consent
service was foreground with the Root package itself recorded as caller.
A post-reboot ordinary-app request prompted automatically and again matched
its own 32-byte canary through app-facing `su`. Root Manager later displayed
zero root grants. After this reboot, ADB ran as the ordinary shell and its
manager-only `rootctl` query was rejected; this is distinct from the successful
app-facing grant and is not a macOS privacy denial. Store account/download
behavior and device attestation were not tested. The primary guest remains
unchanged.

The same fresh fixture reproduced two accessibility/layout failures at
1600 × 900 / 640 DPI: Quick Settings tiles are clipped behind the footer even
at font scale 1.0; at font scale 2.0, Home's labels break poorly and the dock
extends below the viewport. Actual guest screenshots and UI hierarchies are
retained under the fresh QA fixture. Adaptive Home and SystemUI fixes are in
progress. The test restored 320 DPI / font scale 1.0 afterward; lowering those
values is not recorded as a fix or acceptance.

The stricter Quickstep packager contract now has 51 passing focused tests,
pins the reviewed helper/patch/source identities, rejects unsupported runtime
claims, and carries the navigation source-tree hash in its wrapper. A separate
v2 composition passed all 308 file hashes and preserves all 275 non-guest host
entries. Its image/engine bytes match the booted 6e fixture, but that v2 package
has not itself been installed or booted. No primary guest was replaced.

A later post-reboot timeout attempt (`host031-timeout-005`) unexpectedly
returned UID 0 and left one persistent grant. No consent-button action was
intended by the test driver; the user subsequently confirmed they explicitly granted access in that
dialog. Attempt 005 therefore records a concurrent user approval, not an
automatic timeout grant and not a timeout test. The grant was explicitly revoked in Root Manager. The next untouched
request (`host031-timeout-006`) returned exit 125 with “root access request
timed out without a decision”, made no memory-read attempt, dismissed the
consent surface, and left zero grants in the manager. The Mac was reported
locked during that retry; it does not establish visible native presentation.
The earlier Allow once, Deny and Android-only startup observations remain
scoped to their recorded requests. User confirmation resolves the actor attribution for attempt 005; no
automatic-allow defect was established.

### Home 0.9.14 compact follow-up

The platform-signed Home 0.9.14 APK was installed in the disposable 6e
guest and captured at 1600 × 900, 640 DPI and font scale 2.0. The first row
fits the protected scroll viewport. A terminal long-swipe capture also shows
the complete final tile at y=324…652 inside the y=320…660 viewport, with
the icon at y=328…424 and its label above the fixed dock. This corrects two
separate causes: icon sizing ignored the actual font-scaled row budget, and
the scroll content reserved the dock a second time after the dock moved into
a separate fixed slot. Density and font scale remain user-controlled; Home
keeps five columns, native scrolling, full accessibility labels and 48dp
minimum touch cells. Earlier 0.9.12/0.9.13 captures retain the failed terminal
scroll attempts. Broader DPI, orientation, keyboard and rendered SystemUI
acceptance remain open. Host034 bundles the corrected, validated Home/Root
resources and passed the normal build and install guards.

The compact Quick Settings repair changes the pinned AOSP Compose source:
a bounded, clipped viewport holds one vertically scrollable content column,
while the footer remains fixed outside it. Pager content measures its full
height rather than the short remaining viewport. Patch application and the
strict export provenance checks passed; an AOSP rebuild and high-DPI rendered
verification are still required. This source receipt is not runtime proof.


### 24 October compact SystemUI and Root follow-up

The final `4f8a4c33-12ca-495e-98f0-3498c462d1ae` image booted in a new
UUID with fresh writable data and Host GPU0041. Home 0.9.14 and Root 0.5.9
matched their signed resource proof. The root consent service was already
foreground before Root Manager was opened. The disposable fixture is
`QA/host034-4f8a-compactqs-20261024`; its external
`compact-surface-runtime-summary.json` binds the retained captures and results.

Actual 1600 × 900 / 640-DPI captures now show the expanded Quick Settings
content scrolling within its bounded viewport, while the footer stays at
y=660…900. At font scale 1.0 the final row and the complete 48dp edit target
are reachable. At font scale 2.0 the layout uses one tile column; the edit
button was reached and opened the real tile editor with normal blur intact.
An actual Mac-window capture also shows this SystemUI content. This checks
the recorded page and actions, not every tile, media state or notification.
An initial expansion command was lost during configuration recreation: its
XML was Home. That attempt remains recorded and is not a QS pass. The matrix
runner is being changed to wait for the actual semantic surface rather than
assuming a shell acknowledgement or fixed delay means it has opened.

The same check found a separate Root 0.5.9 defect at 225 × 400dp / font
scale 2.0: the fixed native title ellipsized, and a horizontal icon/name row
left only about 57dp for caller text. Root 0.5.10 moves the full title into
the bounded native scroll content and stacks the caller identity for narrow
windows or large text. It also removes the obsolete external-title height
reservation. The caller, explanation and native decision controls can all
be reached without changing the configured density or font scale.

The signed Root 0.5.10 update was exercised on the disposable 4f8 guest.
At 225 × 400dp / font scale 2.0, all three complete decision controls appear
inside the y=128…1568 scroll viewport. At 400 × 225dp / font scale 2.0,
they appear inside y=128…868; each target is at least 192 physical pixels
(48dp) high. Allow once returned UID 0 and matched the ordinary requesting
app's own 32-byte canary in both configurations. Deny returned exit 125 and
made no memory read. A separate untouched request timed out with exit 125,
dismissed its dialog, and made no memory read. Tab navigation focused the
native Deny button and Enter denied the request. The final daemon status
contains zero persistent grants. These are bounded observations, not full
screen-reader or keyboard accessibility certification.

Play Store reached its real sign-in screen again after these Root checks,
with the same guest boot ID. No account login, download, game launch or
attestation verdict was tested in this fixture. RootProbe's portrait request
was temporarily ignored only for the explicit landscape layout test; the
original orientation policy, free rotation, 320 DPI and font scale 1.0 were
restored. Portrait captures remain guest-only evidence under the current
native orientation transport limitation. Primary userdata was not changed.

A new complete-image build now includes Root 0.5.10. The preceding compact
Root acceptance describes an APK update on the 4f8 image; the complete-image
check below records its separate fresh boot. The build helper now derives
its default version from the canonical manifest, preserving explicit
CLI/environment overrides; normal resource validation still rejects a stale
packaged app.

### Complete 1a2d image and Host035 fresh boot

The AOSP build `1a2d490f-186d-44b6-987e-d13831760640` completed with exit 0.
All 21 selected emulator inputs were SHA-256 verified after transfer. The
composed runtime package passed all 309 inventory hashes and retains the
exact GPU0041 backend. Host035 bundles the validated Home 0.9.14 and Root
0.5.10 APKs. The source and package receipts distinguish build/export checks
from the following runtime observations.

The new disposable fixture `QA/host035-1a2d-final-20261024` booted with a new
UUID, fresh writable data, 1600 × 900 / 320 DPI, four virtual CPUs, 4096 MB
RAM and Host GPU. Two initial launches were refused by the disk-space
preflight. Authorized cleanup removed writable images of stopped,
agent-created QA machines and inactive build scratch caches, retaining their
logs, screenshots and measurement artifacts. The successful retry kept the
original six-GB QA disk configuration. Primary instance data was untouched.

Before Root Manager was opened, RootProbe received the automatic native
consent dialog. Allow once returned UID 0 and matched the requesting app's
own 32-byte memory canary. Play Store then reached its actual sign-in screen
in the same Android boot. An Android-only reboot changed the guest boot ID
while preserving engine PID 79504 and the host session epoch. The Root
consent service was already foreground, with the Root package as caller,
before the manager was opened. A new ordinary-app request prompted again;
Allow once again returned UID 0 and matched its own canary. These results
are recorded separately in `fresh-root-check.json` and
`android-only-reboot-summary.json` beside the fixture. They do not cover
Store login/download, third-party process memory, game compatibility or
device attestation.

The new image's six two-minute asynchronous GPU workloads completed with
167,783 measured draw submissions across 720 seconds: 233.03 submissions/s
in aggregate, with individual runs from 205.73 to 239.30/s. Every run reported
zero GL errors. The independent 15-minute observer recorded 31 visible
samples with the same live engine/session, 30 successful keepalives and no
increase in Metal errors, RPC failures, transport fallback or ACK failures.
CPU pixel-copy and staging counters remained zero. The observer retained
2,041 surface wait timeouts as separate telemetry; it does not equate a wait
for an unchanged frame with a presentation error. The external aggregate is
`qa/gpu-final-20261024/final-runtime-report.json`. Its pass applies to this
bounded workload/observer contract, not the entire work queue.

The host presented counter advanced by 82,379 across the 900-second window,
which includes idle and workload-transition intervals. It is a separate
measurement from Android submission throughput. Async completion timing,
physical 240-Hz output and game FPS were not measured. Fifteen process
samples over seven minutes observed engine RSS of 367.8–1,232.2 MiB and player
RSS of 40.4–45.8 MiB; those are sampled resident sizes under the current Mac
load, not peak allocation, private footprint or a total-memory guarantee.

After the soak, the real Store sign-in surface still opened. A bottom-edge
upward swipe left Store resumed in that bounded navigation check. A new Deny
request returned exit 125 without a memory read. Another request received no
decision action, timed out, dismissed its dialog and also made no memory
read. Root Manager then displayed zero root grants. Home was captured with
the supplied wallpaper and its actual desktop, replacing the early first-boot
chooser capture as desktop evidence.

Native IOSurface is active in this QA fixture through its explicit diagnostic
override. Its package identity still correctly reports no production
acceptance. The nested transport record describes the historical 5b330f
backend; later inventory-bound deltas lead to the current ec1562 GPU0041
backend. That ancestor must not be rewritten to claim it built the current
binary. The composer preserves all host bytes. A regression now protects
both the historical layer and the current backend's receipt/delta.

The installer now publishes a verified external promotion receipt together
with its package, invalidates an old sidecar when no receipt is supplied,
and restores both package and receipt if publication fails. The normal
manager's refresh, install and pre-start paths consume that sibling receipt.
The legacy promotion review describes the older 0016→0018→0019→0020 chain;
a separate review for the exact current package and a fresh native lifecycle
run are in progress. No marker is being flipped to substitute for runtime
proof. The primary instance has not been migrated to this image.

### Final-image visual audit follow-up

The first two final-image matrix attempts stopped before drawer capture:
server IME request/window flags disagreed with the IME service's actual input
view state. A direct screenshot showed the drawer with no keyboard while
the server still reported visibility. The runner now sends Back only for
confirmed visibility; an unconfirmed observation sends no navigation and is
recorded for manual review. Missing or malformed diagnostics still fail
closed. XML bracketing remains separate from pixel identity and does not
prove an atomic screenshot.

The two retries captured all five primary surfaces at baseline dark and
1600 × 900 / 640 DPI / font scale 2.0, with no execution error and successful
restoration. Restoration now records effective numeric font equality
separately from raw text equality and restores locale backing state affected
by IME initialization. The earlier failures are retained. Home and drawer
captures show the intended five-column/dock structure and working search
empty/result states. Manual review still leaves large-text truncation,
full terminal-row reachability, Root list scrolling, the effective native
search touch region and carrier marquee/clipping unresolved. Translucency
also exposes an underlying Home label in the drawer; that is a recorded
polish issue, not proof of broken input routing.

Actual final-image native-window compact captures were attempted, but the
host reported occlusion and returned old pixels rather than the current
guest configuration. Those images are excluded from compact acceptance.
The disposable fixture was restored to 320 DPI/font scale 1.0, stopped
through the native Stop control, and its engine process exited. Its logs,
screenshots and reports remain; only its stopped writable QA images were
retired under the user's existing cleanup authorization. A clean runtime
exit code and netsim lifecycle remain explicit gates of the next native run.


### CURRENT GPU0041 promotion and native system-surfaces follow-up — 24 October

The current-host v2 review now binds the composed package manifest, current
backend bytes, build receipt and delta to the package inventory, and requires
a passed native 900-second IOSurface lifecycle proof. It keeps the old
IOSurface backend digest as historical lineage. Donor GL records are checked
for consistency between the receipt and delta; the external donor archives
are not reopened or independently revalidated by this runtime review. Full
package verification covers the shipped artifacts. Neither a metadata marker
nor a diagnostic environment override constitutes normal transport acceptance.

The sidecar loader rechecks the proof and package whenever it consumes a v2
receipt. An identical package can move from the tested staging location to
an installation directory without rewriting the proof: the original observed
paths remain in the report and all content identities must still match. The
create-only writer refuses an existing path, including a dangling symlink.
Focused current/legacy review and transactional installer checks passed:
29 tests, zero failures. The native semantic parser suite passed separately;
the opt-in long lifecycle was skipped in that unit-test invocation.

The first final-image lifecycle attempt booted with Root UID 0, native
IOSurface and hardware ANGLE/Metal. It stopped early because its old
`dumpsys statusbar` markers did not recognize the actual Compose Quick
Settings surface. Its engine exited with code 0 and netsim was removed.
That failed report remains excluded from promotion. The test now uses a
bounded current UiAutomator hierarchy only when legacy markers are absent,
requires SystemUI-specific QS or notification anchors, and still requires
the corresponding native window to be visible and ready. A generic shade,
a hidden window or a Home-package hierarchy cannot satisfy that check.

A fresh system-surfaces retry started at 10:04:51 UTC on 24 October with the
same immutable final 309-entry package, a new UUID, six-GB disposable storage
and strict Host GPU/IOSurface. It cycles Home, Quick Settings, notifications,
volume and Settings. Its private run root is
`qa/native-final-1a2d-compose-semantic-900s-20261024` under the external build
evidence directory. Its status is **running, not accepted** until the final
900-second report, cleanup and promotion review all pass.

Host036 was built for macOS 27.0 with the macOS 27.0 SDK, passed the runtime
and Android APK resource guards, passed strict recursive code-signature
verification, and was installed in `~/Applications/MeoMeoPlayer.app` without
stopping running sessions. Its executable SHA-256 is
`96bd74df812c8dfc062fe2d85c6901038a2a7a7d63d3df6d6c62d105bb49ba95`.
Normal launch through the new accepted-receipt path remains unverified.
The primary Android image and userdata have not been migrated.


The system-surfaces retry completed 900.039 seconds of actual workload
(953.753 seconds including setup/cleanup), visiting the five contexts 94
times in total. All native claims were true, all three bounded pixel probes
observed content, the engine exited with code 0, netsim cleanup was not forced,
and no new engine or runtime crash artifacts were found. Its package stayed
unchanged. However, the external wrapper rejected its report because the
progress record still held the last periodic sample at 870.058 seconds. The
runner had not emitted an actual final progress sample after the loop. The
immutable report and rejection receipt remain in the private run root. This
run is **not accepted for promotion**. The next source change fixes terminal
progress emission and requires a new full-length run; neither the proof nor
the minimum-duration validators are rewritten to admit the old report.


### Final native proof accepted; normal Host036 start verified in part

A new run from commit `d599611` completed 900.158 seconds of actual
system-surfaces workload, with terminal progress recording the same measured
elapsed value. Total setup/workload/cleanup took 948.419 seconds. It visited
Home/QS/notifications/volume 19 times each and Settings 18 times, advanced the
transport sequence by 4,866, and observed nonzero content in all three bounded
IOSurface probes. Hardware ANGLE/Metal, Root UID 0 and unchanged package
identity were verified. The engine exited with code 0, netsim disappeared
without forced cleanup, and no new engine or runtime crash artifacts were
found. Both XCTest and the unchanged external structural validator passed.
The report SHA-256 is
`88b5fc1ab73998b1828b7b7c8cdb93f72552c47b7bc203e115fc93232ca40344`.
It remains at `qa/native-final-1a2d-terminal-900s-20261024` in the external
build evidence directory. The earlier rejected reports remain intact.

The CLI reviewed the exact final 309-entry package against this proof,
created a v2 receipt through the create-only writer, and immediately
reloaded it successfully. A fresh Host036 QA instance at
`QA/host036-normal-v2-20261024` then booted with the identical package and
receipt at the normal sibling location. Its actual app process has no
`MEOMEOPLAYER_IOSURFACE` override. Its session distribution identity reports
`native_iosurface_transport_verified=true`; engine logs identify ANGLE Metal
on Apple M3 Pro. The normal transport received and acknowledged IOSurface
frames with zero recorded transport/ACK errors. Root ADB returned UID 0,
Play Store reached its real sign-in surface in the same boot, and HOME
resolved to `dev.meomeoplayer.home/.MainActivity`. Account sign-in/download
and online game FPS were not tested in this fixture.

Actual native screenshots captured the separate Controls Editor empty state
and selected Tap information. Cross-window dragging remains unverified.
macOS continued to mark the device window occluded; Metal received frames
but presented zero in this observation. The black device-window captures
are not visual acceptance and do not establish resize smoothness or
physical display FPS. A request to expose the new window is pending; the
Computer Use Dock inspection also timed out. No visibility guard was bypassed
to force a result. The normal QA instance remains separate from primary data.

Root search hit testing now has additional runtime evidence. At 320 DPI/font
1.0, independent native Activity launches accepted taps near both parent
edges, outside the 36dp text child, at points 50dp apart. At 640 DPI/font 2.0,
the corresponding edge taps also focused the field. This resolves the narrow
question of whether the parent's expanded region receives these taps; it is
not a full accessibility acceptance. Density was restored exactly and font
scale was restored to the same numeric value. Android normalized the stored
text `1.00` to `1.0`; the original raw mismatch and the supplemental numeric
restoration review are both retained.

### Root list reachability and configuration validation follow-up

The same disposable Host036 instance now has bounded Root list evidence at
640 DPI/font 2.0. Eighteen vertical swipes reached the last application and
the Test footer; the final two hierarchy captures were stable. The final
application's text and enabled Grant target were reachable across adjacent
viewports. They did not fit together with its icon in one viewport, so this
accepts scroll reachability rather than visual compactness. No Grant or Test
action was invoked. Density and font scale were restored to 320/1.0, and the
engine PID, guest boot ID and runtime epoch remained unchanged. Captures,
hierarchies and the report are under the external QA store's
`root-list-high-fontQA` directory.

Commit `56d7974` adds early configuration checks for the same time-zone
identifier contract used by AndroidRuntime, including its empty-value host
default. Legacy key mappings now reject non-finite coordinates while keeping
the existing normalized/pixel interpretation for finite values. Three focused
tests passed with the macOS 27 toolchain. Host036 was built before this commit;
the new checks have not yet been installed into the host application.

Home 0.9.15 is being prepared for APK-update QA. Its source moves compact
scroll interception to the enclosing ScrollView, makes the drawer result
surface opaque, and supplies a native adaptive Home icon using the official
Phosphor house glyph. These changes do not yet have rendered runtime
acceptance. The accepted final image and its proof remain unchanged. The
authorized Azure builder has been resumed and its persistent AOSP cache was
checked; no full-image build is underway at this checkpoint.

### Home APK iteration and current rotation findings

Home 0.9.15 was built from a 27-file frozen inventory on the authorized Azure
builder, platform-signed, downloaded and verified against all 22 exported
artifact hashes. Its APK SHA-256 is
`c57f1bba894e7766702ac6c10bf55cb52af8c86a089c470d7b70824be64de79b`.
The disposable Host036 instance was updated with `install -r`; its system
image, boot ID and engine session remained unchanged. Actual drawer captures
no longer showed the Home label bleeding through the result surface. Files
search and opening DocumentsUI worked. The six-app compact grid reached its
last row after bounded swipes, including on the older 0.9.14 baseline; the
evidence does not support calling that baseline permanently unscrollable.
Large labels still ellipsize at 640 DPI/font 2.0.

The 0.9.15 hierarchy exposed a separate modal-focus defect: both the drawer
result and the underlying Home tile remained accessible as `Open Files`.
Commit `69eaded` adds native accessibility and keyboard focus boundaries,
restores Home focus on closing and guards delayed restoration after reopening.
Home 0.9.16/code 2026102403 compiled and was platform-signed successfully;
its APK SHA-256 is
`bd199ad553f13c2b99af4a7926c31fe0177a0a70a97075859db824892ec356d8`.
Actual modal QA passed the one-result hierarchy and native Tab/Shift+Tab/DPAD containment checks at 320 DPI/font 1.0. A configuration change while the drawer remained open exposed regenerated Home dock buttons at 640 DPI/font 2.0, allowing DPAD focus behind the drawer. Escape closing also left focus on the root container. These failures are preserved in the Home0916 modal QA report; a follow-up repair is required before acceptance.

A valid 2.5-second long press on the Root tile in 0.9.15 launched Root instead
of opening app actions. Source review confirmed that only the Settings tile
had a long-click handler; recycled non-Settings tiles could still advertise
long-clickability. Commit `edff348` adds a native PopupMenu with Open and package-scoped App info for non-Settings tiles and dock buttons; Settings retains its Home settings shortcut. Long presses are consumed and recycled long-click state is rebound explicitly. Home 0.9.17/code 2026102404 compiles locally and is awaiting platform-signed runtime QA. The modal reconfiguration and Escape findings are being addressed separately for 0.9.18. No full 0.9.15, 0.9.16 or 0.9.17 system image has been built. The complete
1a2d Home 0.9.14/Root 0.5.10 image remains the verified delta basis.

Four-state current GPU0041 rotation QA established logical WMS rotations
0/1/2/3 and captured a direct IOSurface for each. Logical portrait captures
were 900x1600 through Android's compositor, while the direct IOSurface stayed
1600x900 with sideways content. Rotation 2 produced upside-down direct content.
The earlier probe incorrectly parsed physical DisplayInfo rotation and its
rejection remains intact; the corrected probe used the logical WMS rotation
fields and verified restoration of every changed rotation policy. This is a
confirmed native orientation gap, not a fixed result. The producer does not
currently carry logical rotation metadata. An event-driven guest display
watcher and a typed orientation codec are being developed separately before
production transform/input integration. No software-rendering fallback or
per-frame CPU screenshot path has been added.

Commit `23482dd` rejects native initial frame pools whose tight three-slot
RGBA allocation already exceeds 128 MiB. It runs only when native transport
is selected and does not change generic resolution/DPI ranges. Ten focused
tests pass, including 4K, impossible 8K, checked overflow and the largest
whole-pixel arithmetic boundary. Passing this lower-bound check is not an
allocation guarantee; the native IOSurface allocation-size check still owns
stride and platform alignment. The host with this change has not yet been
built or installed.

### Display orientation helper acceptance and Home modal follow-up

Commit `2889e1c` adds the bounded Swift orientation decoder and pure coordinate
transforms; all ten focused tests passed. The guest DisplayWatcher was compiled
and exercised through the disposable Host036 authenticated ADB session. It
reported rotation 0/2 as 1600x900 and rotation 1/3 as 900x1600, advanced state
generations 1 through 4, and retained the generation for heartbeats. Both
explicit stop and stdin EOF exited with status 0; the owned helper process was
absent after each shutdown. The original free-rotation policy and settings were
restored. The accepted external report is `display-watcher-QA/live-20261024T120409Z/qa-report.json`
under the Host036 fixture, SHA-256
`7fe65d6c43a4b890b4e946fdc0e0ff79c38a91e952360253513d1f47e1cad521`.
This establishes the guest event contract only. Production resource packaging,
watcher lifetime, Metal projection and input integration are still underway;
DisplayManager events have no atomic pairing with IOSurface pixel posts.

Commit `9d87ce4` makes the rebuilt Home dock participate in the same modal
accessibility and keyboard boundary and excludes the Home root container as a
focus restoration target. Home 0.9.18/code 2026102405 compiled locally; the 71
relevant resource, packaging and adaptive-budget checks passed. Runtime
regression acceptance is pending a platform-signed APK. The existing
Home0916 density/font and Escape failures remain preserved.

A native window zoom action and its reversal were exercised on Host036. The
actual captures still showed a black canvas and Metal metrics still reported
window occlusion with zero presented frames. Those captures do not establish
resize smoothness or successful desktop projection. No visibility guard was
bypassed. Reviewed source through `a29cc51` was pushed to the existing private
repository; later work remains subject to review and a subsequent push.

The user confirmed on 24 October that Home should retain five columns when
there is room and adapt to three or four on narrow displays to preserve usable
touch targets. The existing adaptive column policy is retained; a five-column
layout is not forced into a 225dp-wide portrait workspace. This is an explicit
product decision, not a new runtime-acceptance claim.

Home0918 runtime checks observed native Open/App info long-press actions without
a release-triggered launch, Settings long-press behavior, Tab/Shift+Tab/DPAD
containment and Escape focus restoration. A verbose `uiautomator dump` returned
two Open Files nodes, while `dump --compressed` returned one at both 320/font1
and 640/font2. Android documents that INCLUDE_NOT_IMPORTANT_VIEWS explicitly
includes NO_HIDE_DESCENDANTS views. The raw full-dump duplicate count alone is
therefore not a product-failure criterion for this native exclusion mechanism.
The original reports remain intact, with a separate parent adjudication; no
TalkBack or arbitrary-service acceptance is claimed. A separate reachability
campaign is checking compact scroll gestures inside the actual container and
using the real portrait PNG/WMS geometry before any further Home source change.

The corrected reachability campaign is complete. At landscape 640 DPI the
actual scroll viewport was `[0,320][1600,660]`; two swipes inside that viewport
brought the last SystemUIProbe tile fully into view at both font scales 1.0
and 2.0 (70.75dp and 82dp respectively). Repeated terminal captures were stable
and reverse swipes returned to the initial position. Portrait captures were
verified as 900x1600 against PNG dimensions and WMS. The six-app font-1 grid
already fitted; the font-2 last tile was also fully visible. An additional
portrait swipe opened the launcher drawer and is recorded as that interaction,
not as a scrolling pass. Original density, font and rotation settings, boot
identity and engine PID were restored. Post-restoration UIAutomator dumps
failed to become idle twice, so this is bounded reachability evidence, not an
unqualified accessibility pass. The report is
`home0918-reachability-QA/home0918-reachability-QA-report.json`, SHA-256
`357ef5964240fcec5bedff5196b98a1efff6177982e3bfb8735ca99ce5fdd11f`.

After the user exposed Host036, native Metal metrics recorded 153 nonzero
presentation timestamps and 87 distinct frame sequences according to the
Metal telemetry, with zero recorded GPU errors,
CPU pixel copies or display upload bytes. Window visibility changed during the
observation, so these counts do not establish sustained FPS or resize
smoothness. An actual Mac capture subsequently showed the Android app drawer
and native host chrome, rather than a black canvas. The capture is retained as
`host-captures/parent-before-orientation-integration.jpeg` in the external QA
store. It is a baseline of Host036, not acceptance of the in-progress host.
The unique-content counter compares frame sequence numbers; it does not hash
pixels or establish that each counted frame contains a different image.

The first real Swift `GuestDisplayWatcherSession` run at commit `9d3921f`
failed its initial-state deadline while ADB was UID 0. UID 2000 was not
attempted. Exact process/session/boot identity and UID 0 restoration passed;
the owned helper process and remote JAR were absent after cleanup. The failed
report remains intact under
`swift-display-watcher-QA/live-20261024T124239Z/qa-report.json`. The earlier
successful Java helper run and seven passing lifecycle unit tests do not
establish that this production Swift launch path works. Diagnosis and a fresh
runtime run are required before host promotion.

The watcher timeout was isolated with the same ADB argv in Python and Swift,
and independently with a local long-lived shell process. The frozen
Foundation `read(upToCount:)` reader delivered the small flushed records only
after EOF. Commit `7fd18be` changes the reader to `readabilityHandler` plus
`availableData`. Commit `8efba2b` retains final-output drain coverage and adds
a bounded test whose child waits on stdin, proving delivery before exit
without a sleep-based scheduling assumption; all eight lifecycle tests pass.

A fresh immutable `7fd18be` harness then passed against the real disposable
guest at both UID 0 and UID 2000. Each phase received the initial 1600x900,
rotation-0 state and survived 16.5 seconds with no failure callback, exceeding
the 15-second watchdog deadline. Stop returned and no owned process or new
remote helper remained. UID 0, the original boot ID, runtime epoch and engine
PID were restored. The API does not expose heartbeat callbacks; this accepts
liveness under the watchdog, not individually observed heartbeat callbacks.
The report is `swift-display-watcher-QA/live-20261024T125744Z/qa-report.json`,
SHA-256 `a4cc5d54fff8ab02db8ba4cd996a764af8311c03f5ac33996a867cf38544b65a`.
The original timeout and raw diagnostics remain intact. Production Metal,
input, reconnect and actual window integration are separate gates.

Full AOSP candidate run `4772cd61-3760-4b77-94a1-c952b8d00e7e`, using the
frozen Home0918 source, reached `succeeded_build_not_boot_verified` with exit
0 on the authorized Azure builder. Selected artifact export, local hash
verification, packaging and fresh runtime acceptance remain required. This
build status does not replace the immutable accepted 1a2d package or its
native 900-second proof.

Commits `0ca1cad` and `994d090` integrate logical orientation with native
Metal presentation, physical input mapping and the host-owned watcher
lifecycle. The frame store publishes the native transform directly to the
Metal coordinator before admitting the matching frame, rather than relying
on a later SwiftUI update. Pending orientation retains the last valid image
and logical size while blocking input; contact release uses the previous
mapping. Repeated unchanged frame geometry does not republish host layout
state. The orientation requirement is an explicit caller flag, preserving
native diagnostic callers that do not own a watcher. These changes do not
make DisplayManager events atomic with guest pixel production.

A coherent focused run passed 52 tests: 21 host tests and 31 core tests,
including hardware Metal readback of a non-symmetric 4x3 texture at all four
rotations using independently authored expected pixel orders. Macro parser,
playback fencing, persistence and contact allocation were included. The
readback exists only as bounded diagnostic support; it is not a production
CPU presentation path or a live guest input result.

Host037 was built from clean source `994d090` and passed strict codesign
verification. Its Mach-O records minimum macOS 27.0 and SDK 27.0. The bundled
Home and Root APKs are the accepted platform-signed 0.9.18/0.5.10 pair. The
freshly built watcher JAR matches its bundled receipt; its dex payload is
byte-identical to the helper used by the accepted real lifecycle run, while
the JAR archive hash differs. The build receipt is
`qa/host037-build-verification-20261024.json` under the external engineering
store. Host037 has not yet been installed or accepted through actual window,
reconnect, resize, control-placement or live four-rotation input checks.

### Pause/reconnect integration and live input checks in progress

The user confirmed five Home columns at normal widths, adapting to three or
four where five accessible touch targets no longer fit. This is the accepted
layout policy, not an instruction to keep shrinking five columns indefinitely.

Review found that intentionally pausing the guest also stops its display
watcher heartbeat. The host must stop the helper and release held input before
pausing, then resume Android and establish a fresh watcher before admitting
input. The in-progress host also exposes Pause/Resume and Reconnect Display in
the native Device menu. Host037 remains an immutable earlier build; the next
host build and an actual pause longer than the watchdog threshold are separate
acceptance gates.

The live TouchReceiptProbe has received the three expected taps at rotation
zero. Subsequent portrait checks have not yet passed. Early harness attempts
had a missing native-frame lease completion and incorrect coordinate/receipt
expectations; those failed reports remain preserved. Later attempts complete
native leases and receive new frames, but the expected portrait touch receipt
is still absent. Metal texture rotation tests do not close this real Android
input gate. The engine input coordinate contract is being investigated before
any production mapping change or success claim.

A bounded follow-up isolated the rotation-90 coordinate contract with one
known touch identifier and a stable probe Activity. Sending raw `(180,480)`
reached logical guest coordinates about `(480,1420)`, while the current mapped
payload `(1119,180)` reached `(180,481)`, as expected. Both down/up pairs were
received, and raw EVDEV records matched the submitted physical coordinates.
The report is `logical-input-QA/candidate-20261024T134904Z/candidate-report.json`
under the Host036 fixture, SHA-256
`e456dfb275325e666d9cf79a7a9dce3b213a8010e9eb5ee01bfc37a18a242c69`.
This supports the existing rotation-90 mapping; it does not accept all four
rotations or identify the earlier receipt-readiness race conclusively. The
probe and owned helper were removed, and the same boot/PID/root/rotation
baseline was restored before the next bounded campaign.

The next host source serializes pause/resume and display reconnect against
session identity, process liveness and bridge identity. Successful console
transitions publish the current guest state before superseded requests hand
off, while Stop/replacement wins invalidate the old operation. Intentional
pause stops the owned watcher before halting Android; resume re-establishes
the helper before input becomes available. Periodic guest ADB observations
are skipped while paused or transitioning. A recovered watcher clears only
the device-owned display issue it reported, preserving unrelated errors.
The target compiles and the 29-file macOS policy check passes; actual
Pause/Resume, failure recovery and keyboard/menu captures remain pending.
Console timeout semantics remain a separate limit: a returned command error
is not independent proof of whether the VM processed that command.

### Home0918 full image exported and composed; Host038 ready for live QA

The full AOSP run `4772cd61-3760-4b77-94a1-c952b8d00e7e` produced 33 selected
files. Their remote hashes were checked again before and after the resumed
transfer, and every local file matched before atomic publication. The prior
uncompressed userdata transfer was interrupted with its partial and logs
preserved; only that mismatched file resumed using compressed block delta.
32 already verified files, including the system image, were not rewritten.
The final export receipt SHA-256 is
`130e2dc1b0f54c1fde6bcc782c209048df0a98f57ef8cc41eab36e98b6e18b3d`.
Azure cleanup confirmed only the owned temporary SSH rule removed and the
build VM deallocated; disks, source/cache and SonataHost were retained.

The guest package and GPU0041 composition both used required `clonefile(2)`
mode with no fallback. A private normalization view placed the unchanged
data-tree input bytes under the ABI root expected by the canonical emulator
input inventory; the published export remained unchanged. All 309 composed
manifest entries were independently hashed with no missing or changed file.
The composed manifest SHA-256 is
`dc51ce0df69093d2c103049b4cb806bd1986063a1af345763452b1f3066d037a`.
This candidate has not been installed or accepted by a new native lifecycle
proof. Home/Root versions and pre-baked Google services metadata do not prove
boot, Store account/download or Play Integrity behavior on this new image.

Host038 is the signed development build of `b5f142d`, using SDK/minimum macOS
27.0. Its helper receipt and accepted lifecycle helper dex payload match.
The source was pushed to the private repository after the source audit; the
audit found no blocked artifacts or high-confidence secret match. Actual
window checks remain separate from that static result.

A supposed stale-display failure was adjudicated before restarting Host036:
the screenshot tool read the backing store of an occluded window. Metal had
received 146415 frames but intentionally skipped 146167 draws for visibility.
Native AXRaise immediately presented the current Home. Later metrics recorded
5801 nonzero presentation timestamps and zero GPU errors/CPU pixel copies.
No renderer change is justified by this observation. The normal, stopped
empty, and Controls Editor keyboard-selection states were captured before
the host replacement. Tab/menu-focus attempts that left focus on the window
are not counted as successful keyboard traversal. The owned QA VM then
stopped normally with its session-scoped command, and the child quit.

### 24 October: metadata correction, display recovery and current acceptance

The full Home0918 export carries Android API `36.1`. The initial normalized
packaging input omitted its `source.properties`, exposing a legacy fallback
that wrote API `36`. The packager now derives the full API from `build.prop`
when needed and rejects conflicting or malformed declarations. The 39
packaging tests pass. The corrected, uninstalled composition has 309 verified
inventory entries and manifest SHA-256
`a3551c89c8fca1eaa358555b394b2d2b8c8530960b80e444f718223c715c750f`.
The original export and rejected package remain preserved.

The first corrected-package workload ran for 900.71 seconds through 95
system-surface contexts on hardware ANGLE/Metal and IOSurface. Android exited
with status 0, netsim cleaned up, and package bytes remained unchanged. Its
outer validator nevertheless rejected the report: the initial display size
was recorded as `0×0`, although all three physical pixel probes were
`1600×900`. This is a failed acceptance result. The immutable report SHA-256
is `4800f1bfa0bd3f777f2dc2a57181dd47570452c4fe3a4e3b822e7936ee6240bd`;
it must not be used as an accepted promotion proof.

The harness now records dimensions from the physical frame that satisfied
the display gate, retaining the expected-size checks and strict outer
validator. A fresh run confirmed `1600×900` reporting, but stopped after
77 seconds because Quick Settings did not pass the native visible-window
gate. Its UI hierarchy contained the expected visible QS anchors, while the
window snapshot reported no surface, not ready and not visible. Android again
exited cleanly. The mismatch is under investigation; no visibility condition
has been removed, and this run did not complete the requested 900 seconds.
The new full image remains unpromoted and uninstalled.

Actual Host038 checks verified a pause longer than the watcher timeout,
resume in the same Android boot, an owned watcher failure banner and native
menu recovery. The full reconnect cleared the retained display and waited
for a new frame at an idle Home. Host041 therefore has a narrowly guarded
watcher-only reconnect path that preserves the healthy IOSurface transport
and last valid frame. It retains the fresh-frame input barrier. Compilation
and focused tests pass; controlled failure recovery on Host041 is still
pending and is not established by the Host038 observations.

Host041 also propagates only the owning shared-store path when launching
the manager or a per-instance app. The actual manager-to-instance Settings
flow opened the stopped B36 fixture with its correct store, UUID and nonce,
without starting Android. Supplied Player and Device Icon Composer sources
match the packaged source inventory.

The native Advanced Settings catalog now lists input macros as available
when unavailable settings are hidden. Normal, no-match, keyboard-caret and
unavailable-option states were captured. The macro command reference uses a
bounded native popover; opening it and dismissing it with Escape preserved
the editor. A three-command Settings/Home macro parsed, saved and matched
the persisted JSON. Playback and recording were not exercised in that check
because Android was stopped. Validation errors exposed a sheet-layout defect
that clips the editor header. A native SwiftUI repair and new actual captures
are required before accepting that failure state.

The separate Controls Editor showed its supported-tool list and information
pane. The Down key changed selection from Scroll to Pinch and the actual
rendered information matched Pinch. One accessibility snapshot retained the
previous subtitle; this is not counted as VoiceOver acceptance. Live placement
and all four rotation/input phases remain separate uncompleted checks. The
latest four-rotation attempt was cancelled after a harness stall before any
touch was sent; cleanup restored the QA device and removed its probe. It is
not evidence of a production touch-mapping failure or a successful campaign.

The source audit at `f564aa4` scanned 747 files with zero blocked artifacts
and zero high-confidence secret matches. Conservative path and credential
review findings remain. GitHub still reports `iamducnhat/MeoMeoPlayer` as
private. This audit does not establish asset licensing or readiness for a
public release. No 240 FPS gameplay, Play Integrity verdict, Store account
login/download, complete accessibility acceptance or completion of the
entire queue is claimed.

### 24 October follow-up: accepted native workload and installed QA image

A new, independent r3 run passed the unchanged outer wrapper with exit 0.
It used the physical-dimension reporting repair at `f564aa4`, the signed
Host041 RuntimeBridge, and the same corrected candidate. The workload lasted
900.064857 seconds, accepted 93 system-surface contexts, progressed native
frame sequence 65→4639, and captured three nonzero physical IOSurface probes
at `1600×900`. Hardware ANGLE/Metal, root UID 0, unchanged package bytes,
normal Android exit 0 and unforced netsim cleanup all passed. No software
renderer marker was observed. The final proof SHA-256 is
`3eceb3866df797efd5abd5e20fb459332c12337aec0fcaeb5987ff3b88118d7c`.
The earlier zero-dimension report and short QS failure remain negative
artifacts. The retry did not change or weaken the QS visibility parser.
This system-surface stability result does not measure gameplay at 240 FPS.

The current-host v2 promotion review accepted that r3 proof. The native
manager's Runtime importer then installed the full image in the B36 QA
library. The installed manifest and promotion metadata match the candidate;
all 309 installed inventory entries and the previous backup were verified.
The four protected configuration/profile/macro files remained byte-identical
at publication. The previous system and receipt are retained. The canonical
user library was not replaced.

The existing B36 userdata belongs to the earlier guest image. A start first
required the documented Runtime refresh; a subsequent start exposed an
installed-loader inconsistency: AppModel loads a sibling v2 receipt, while
host-only migration currently reloads the same package without that receipt.
The resulting native-transport capability mismatch produces a misleading
package-changed error. A shared installed-package loader is being repaired.
The full guest image change must still fail host-only migration; the repair
must not silently reuse that old userdata with a different Android image.

A separate device was created through “Create Device from These Settings”,
preserving the earlier instance and assigning fresh userdata and identity.
“MeoMeo Android 16 Home0918 Final QA” uses UUID
`E5ED1C30-EAA3-4FA5-876A-E8DC256826C4`, 4 cores, 4 GB memory, a 6 GB disk and
Host GPU. It booted the installed full image and rendered actual Home in the
native player. Root/Store consent and the high-density matrix on this fresh
device are being checked separately; the prior device's observations do not
substitute for them.

The footer-only Macro layout candidate in Host042 failed the same native
keyboard reproduction and was not accepted. Host043 adds native fitted
presentation sizing with min/ideal bounds. Actual captures now retain both
the Library and editor headers in normal, validation-error and invalid-save
states. Normal keyboard input, error-to-valid recovery and Command-S saving
were exercised. An invalid Command-S left the saved JSON byte-identical, and
selecting the library item restored its valid source. VoiceOver and Full
Keyboard Access remain unverified. The binding UI guide records this native
presentation contract and its observed limits.

The fresh source audit at `1722232` passes with the same conservative review
findings, and that revision is pushed to the private repository. One manager
process timed out during native UI inspection; its sample was preserved and
the owned QA manager was restarted before installation. No root cause or
general stability fix is claimed for that isolated host-process incident.

### 24 October: fresh consent, adaptive Home and loader follow-up

The fresh E5ED device completed a separate Root/Store check in one Android
boot. Before Root Manager was opened, an ordinary probe received the automatic
consent dialog. Allow once returned UID 0 and read its own 32-byte canary; the
next request prompted again. Deny and an untouched timeout returned exit 125
without a memory read or persistent grant. Actual Play Store sign-in surfaces
were captured before and after those requests in the same boot. The probe was
removed and Home restored. Account login, downloads and Play Integrity were
not tested. Evidence is in the B36 QA library under
`Acceptance-home0918-e5ed-20261024/0700`; the final path component is a literal
directory name, not an acceptance label.

Actual density checks covered landscape 1600×900 at 320 and 640 DPI, portrait
900×1600 at 640 DPI, and font scales 1 and 2. Visible tiles retained at least
48dp touch bounds without overlap. Home kept five columns in landscape and
used three at the narrow portrait size. Large text can truncate labels; this
is not complete accessibility acceptance. The user confirmed five columns
normally with three or four when the available width requires it.

The Home0918 drawer hierarchy exposed Home tiles behind the modal drawer.
Home0919 keeps that grid measured but invisible while the drawer is open,
then restores it and returns focus to Search. The platform-signed APK was
checked on E5ED at 320 DPI/font 1 and 640 DPI/font 2: only the drawer grid and
one Files tile remained in the hierarchy, DPAD and Tab stayed within the
drawer, and closing restored Search focus. Home bounds survived a compact
scroll/open/close round trip. This verifies native hierarchy and keyboard
behavior on that updated-APK fixture, not independent TalkBack acceptance.
The full image still contains Home0918 until a new AOSP build is exported
and accepted. The source repair is `30193eb`; its QA receipt is
`QA/home0919-focus-repair-20261024/home0919-focus-repair-receipt.json`.

The shared installed-package loader repair passed 23 loader tests and the
host-update compatibility checks. Actual Host044 startup on the old B36
device now reaches the intended guest-image mismatch gate instead of the
false package-changed error. No old Android VM starts, and its userdata stays
preserved. The failure/footer captures cover narrow and wide windows; the
status badge remains on one line. Running/APK-progress footer checks and
keyboard traversal remain pending. A subsequent source change replaces the
raw image hashes in that failure message with the supported recovery path;
the revised copy has not yet been captured in a new host build.

The fresh player's orientation watcher later stopped while Android remained
running. No parent failure signal had been sent. Native Reconnect Display
started a replacement watcher and cleared the banner in the same engine,
runtime epoch and guest boot, but the actual player still showed a black
display and zero received FPS after raising it. Recovery is therefore not
accepted yet. The original guard's missing-field refusal is preserved; its
corrected dry-run uses the actual session schema without weakening the
process identity fences. A separate instance-process sample shows synchronous
command-directory reads on MainActor; moving those reads to a serialized
background worker is in progress. Neither observation establishes the cause
of the separate manager timeout.

### 25 October: consumer recovery and live controls

A second native Reconnect Display action recreated the display consumer while
the watcher was healthy. Actual Home returned without changing the Android
engine, runtime epoch or guest boot. Later native captures show Settings and
Home updates again. The time to the first recovered frame was not measured.
The earlier Mach wait stacks and unchanged periodic log line do not prove a
deadlock: the request/reply calls use bounded receive timeouts, and logged
publication counters are not live occupancy measurements. No speculative Mach
protocol patch was made. Watcher-only recovery remains a separate acceptance
gap, particularly the pending-frame/input boundary and the early dismissal
of its recovery banner.

On that recovered Host043 session, a saved three-command macro opened
Settings, waited eight seconds and returned Home. A bounded foreground sampler
observed Home → Settings → Home, and a timed native window capture showed
Settings during playback. Recording then captured a real focus tap, a mapped
touch and the native Home action as editable DSL with balanced down/up events.
The generated source validated and matched the saved document. Replay of the
recorded document is still unverified; ordinary DSL playback and recording
are distinct results.

The separate Controls Editor was checked with a live canvas: Add at center,
physical-key recording, marker dragging, arrow-key nudging, Save and reopening
the persisted position all worked. The first two coordinate attempts missed
the marker and are retained as unsuccessful tool attempts. A later drag moved
it from the center, and the property sliders and JSON agreed on the resulting
normalized position. After moving the QA binding over Settings, pressing its
physical T key opened the actual Android Settings activity. Home was restored.
Cross-window dragging from the palette, all four rotation/input phases and
VoiceOver remain unaccepted. Evidence lives under B36 `Metrics-host043` and
`host-captures`; this does not establish the entire controls catalog.

The off-main command poller at `f93b822` passed seven command-channel tests,
including serialized consumption/order and cancellation. The orientation
window-size memory repair at `d1dd34a` passed 23 geometry tests. It remembers
at most four canvas widths per player so a temporary portrait app does not
permanently shrink the landscape window. Actual orientation round-trip and
resize checks on the next signed host build remain required. The source
through `8635f16` was audited and pushed privately; the later geometry commit
and in-progress display-boundary work are not included in that push.

### 25 October: Host045 request-boundary build and startup snapshot

Host045 built from `a698ae0`. The release receipt is
`E/qa/host045-request-boundary-build-receipt.json`, SHA-256
`b6ff99cdc49c5893d3fc11ed3ecb7ec2d4372fd84cb6c9374f3eb0fb5d436d21`.
The previously running E5 child stopped normally with engine PID `57327`; a
new child from Host045 then started manager PID `24058`, per-instance app PID
`24291`, and engine PID `24350` in runtime epoch
`EB91ACAB-BF66-45CA-AB89-FCC0C33C1D8C`.

The actual Home surface became visible and the boot-progress state cleared.
A bounded startup snapshot recorded native IOSurface upload, zero CPU pixel
bytes copied, zero Metal errors, and 88 surface frames with 87
acknowledgements. The captures are
`QA/host036-normal-v2-20261024/host-captures/host045-e5-startup-current.jpeg`
and `host045-e5-running-wide.jpeg`; the corresponding metrics are under
`QA/host036-normal-v2-20261024/Metrics-host045/`. This is startup evidence,
not a long stability run or a 240 FPS result.

Rotation, live resize, and failure-state checks remain pending, including
runtime acceptance of the orientation size memory repair. At the time of this
startup snapshot, the Home0919 full AOSP export run
`adcdda1b-4c14-4765-8d7e-56dbb39c7871` was still active and had not been
verified.

### 25 October: Host045 recovery and process-role addendum

The old-device-image check on Host045 rejected the image during host preflight,
before the old VM started, and preserved the existing userdata. The capture is
B36 `host-captures/host045-old-device-image-mismatch.jpeg` (under
`QA/host036-normal-v2-20261024/host-captures/`). It shows the new humanized
changed-image recovery message. The first verification-state capture briefly
showed a setup error before settling on the expected mismatch, so that
transient state remains a limitation of the check.

A Tab capture also exists, but focus stayed on the window. It does not establish
full keyboard acceptance.

### 25 October: Host045 watcher recovery and recorded macro replay

A controlled watcher stop sent `SIGTERM` to watcher PID `24682`. The same
Host045 session remained in place: per-instance app PID `24291`, engine PID
`24350`, runtime epoch
`EB91ACAB-BF66-45CA-AB89-FCC0C33C1D8C`, and guest boot
`dbd1b2fa-81d1-465f-b4fe-89c5a3b73d48`. Replacement watcher PID `27494`
reconnected without an engine restart. The last Home frame stayed visible
while the recovery warning waited for a fresh frame; the warning later cleared
and Settings and Home rendered again. The recovery took tens of seconds, and
the first-frame latency was not timed, so this is not low-latency recovery
acceptance. Evidence is in
`B36/Metrics-host045/watcher-native-recovery-observations.json`.

The first unfocused physical T stayed on Home, which does not establish an
input fence. A later focused click followed by T reached Settings, but that
does not isolate a key-only path. Recorded macro replay did run through the
native Run action: an observer sampled 151 states as Home → Google Settings
(the last retained Settings subpage) → Home, and Stop Macro disappeared. The
replay receipt is `B36/Metrics-host045/recorded-replay-receipt.json`, SHA-256
`ca51ae70ec913ee30f557552b68eb4fee50572e824f81fd07d4619b749932ec3`.
There is still no per-event MotionEvent proof.

### 25 October: Host045 four-rotation input and Host046 hint build

The native physical-T campaign on Host045 reached the same normalized target
`(0.69, 0.17)` at rotations 0, 1, 2 and 3. The window was focused for every
case, and every receipt contained a balanced down/up pair at the same point.
The raw coordinates were rotation 0 `(1102.9297, 152.98438)`, rotation 1
`(619.959, 272.99805)`, rotation 2 `(1104.0039, 154.00098)`, and rotation 3
`(621.00195, 271.97266)`. The guest display sizes were `1600 × 900` for
rotations 0 and 2, and `900 × 1600` for rotations 1 and 3. The probe was
removed and the native Home and rotation baseline were restored. The receipt
is
`QA/rotation-input-QA-20261024/native-host045/runs/host045-native-r4-20261025/parent-four-rotation-observations.json`,
SHA-256
`9291f80dd2ba1936c63e1c1bcbfbad5b6534e900a93c6fa3dd82e1e206590698`.

This supports the orientation width round trip. It does not establish
continuous live-resize smoothness, full-screen transitions, screen changes, or
an atomic pixel-rotation transaction. The full runbook gate remains false:
the in-memory transform, watcher and request-boundary state are not exposed;
the campaign exceeded its 180-second plan; the first portrait revalidation
hit a fixed-name receipt write refusal after its fence check and a later
helper completed the revalidation; and no atomic pixel-rotation claim was
made. The capture windows were `3024 × 1880` for rotations 0, 2 and the
restored state, `958 × 1880` for rotation 1, and `958 × 1882` for rotation 3.

The source fix `802b203` for portrait control-hint geometry was therefore
still pending at the time of this Host045 campaign. Host046 then built cleanly
from `219eaeb`; its executable SHA-256 is
`7c89022c7f78d29871da786376f59199fb01f5d42f9a7c08c9218262d54e2719`, and its
release receipt is
`E/qa/host046-live-hints-build-receipt.json`, SHA-256
`becbd1a186a55c899259cd8b4769bdef5fd4487ae40f5f2b3431d0c7d296447c`.
Host046 has not been installed or promoted yet, so the hint alignment fix
still needs actual Host046 screenshots.

The Home0919 full AOSP export subsequently completed with all recorded hash
checks passing. The system image SHA-256 is
`6efa6ff6c5562b5888af2cd116b355c70949289b3092b7d97aa99d7b3878f11a`;
the selected-export receipt SHA-256 is
`0b392a86479a2caae15faad9e76ebe5fcf4b097289c4b6844a1818fc1dee6583`.
Azure was deallocated and its temporary schedule rule deleted;
the build cache was retained.

### 25 October: Host046 bounded live-hint QA and Home0919 candidate

Host046 was exercised in a bounded live QA run from source revision
`219eaeb`. The portrait r1 hint marker visually followed normalized `(0.69,
0.17)` on the actual `900 × 1600` guest canvas. Empty-editor, selected QA Tap,
and Tab placement-focus captures were recorded. Portrait r3 and landscape r2
and restored r0 retained the saved mapping, and the rotation policy restored
exactly. Native Pause disabled guest navigation; Resume returned fresh running
frames. Native Stop was requested after restoration and engine PID `51435` was
absent. The receipt is
`QA/host036-normal-v2-20261024/Metrics-host046/native-hints-observations.json`,
SHA-256
`37c7bf601024a724d4db0778471c033e43defab99dc3f013b1559a8130b4f468`.

This accepts the bounded hint, keyboard-focus and orientation-round-trip
observations for that Host046 session. It does not accept continuous resize,
fullscreen, physical presentation FPS or full accessibility. The initial
Command-Shift-A tool attempt did not open the editor; the toolbar-overflow
Controls Editor path did. No Host046 touch MotionEvent rerun was performed;
the four-rotation physical-key receipt belongs to Host045. The three-case
matrix remains incomplete, the diagnostics preserve the explicit-touchscreen
search versus implicit-focus distinction, and the focused source tests at
`6bc838b37` were not rerun live. The guest base was still full Home0918 with
the platform Home0919 APK update, so this is not a claim about the full
Home0919 image.

The Home0919/GPU0041 candidate composition passed its 309-entry packaging and
required-clone checks and was uninstalled and unpromoted at that point. Its candidate
receipt is
`QA/host045-home0919-gpu0041-composition-qa-20261025.json`; the receipt
explicitly records `native900_run=NOT_RUN`, no runtime launch, and Play
Store/Play Integrity as not validated. The strict Host046 900-second run was
then prepared and released for launch after this composition check; its final
result is recorded in the later native900 section below.

### 25 October: Host046 strict native900 acceptance and QA-store import

The first Host046 native900 attempt failed closed before Android boot because
the host storage gate measured 11,475.78 MB available against 19,660.80 MB
required. Its report remains preserved at
`QA/native900-home0919-host046-900s-20261025/native-iosurface-lifecycle.json`;
the gate was not weakened and no software-rendering fallback was enabled.

After approved old QA userdata and cache cleanup, retry R2 ran with the
unchanged native900 wrapper, frozen source archive `219eaeb`, Host046, and the
candidate-only GPU0041/Home0919 composed system. The final report is
`QA/native900-home0919-host046-900s-r2-20261025/native-iosurface-lifecycle.json`,
SHA-256
`f926b77359c2e04a29bb8a874ceef162e2170089611f4dcf000a3a8e6b57a6f0`.
The report passed with seven of seven selected tests, a 900.20884275-second
workload, Host GPU plus ANGLE Metal evidence, native DisplayBridge IOSurface,
no MMAP/software fallback, root UID 0, Google Play Store present, and clean
runtime/netsim teardown. Home and Settings alternated for 91 recorded
contexts; guest frame-sequence progress and three bounded nonzero interior
IOSurface probes were recorded. The production path records no CPU frame copy
or CGImage conversion. The canonical manifest was unchanged before and after
the run (`6a808e56d522e5bc3938d5abad17f0b2d0e9c81567726f5186a26f324c6112b4`).

This acceptance is scoped to the guest lifecycle, Host GPU declaration,
IOSurface transport and Android workload. The native900 test does not create
an `NSApplication`, `NSWindow` or host MetalView; its “visible” checks are
guest UI hierarchy checks. It therefore does not establish macOS window
occlusion behavior, resize smoothness, host presentation FPS or a 240 FPS
result. Its frame-arrival telemetry is transport polling/presentation-store
telemetry rather than a per-frame macOS jitter measurement. The host GUI and
resize acceptance remain separate evidence streams.

The frozen `MeoMeoRuntime` promotion review then wrote the create-only receipt
next to the candidate at
`QA/meomeo-gpu0041-host045-home0919-sdk361-adcdda1b-composed-20261025.promotion.json`,
SHA-256
`dc5fa003e6f234f0fee11f94ab720280f2e247a14197203c98362a823583d7b9`.
It is schema `meomeoplayer.managed-host-current-promotion.v2` with
`eligible=true`, `displayTransport=iosurface`, and the R2 proof hash above.
The command was create-only; it did not install a system or migrate userdata.

The parent then imported that receipt into the isolated B36 QA store at
`QA/host036-normal-v2-20261024/Systems/`. Read-only verification found the
current `MeoMeoAndroid.meomeosystem` release
`gpu0041-host045-android16-home0919-sdk361-adcdda1b-composed-20261025` with
the same manifest hash. All 309 manifest entries matched size and SHA-256,
with no missing, extra, mismatched or symlink files. The installed promotion
receipt remained `eligible=true`, and the previous Home0918 and 1a2d rollback
packages remained present. This was an isolated QA-store import; it did not
change the primary user catalog or claim a guest boot after import.

### 25 October: Host046 RootProbe v4 companion canary acceptance

The fresh Host046 Home0919 guest ran RootProbe v4 from
`QA/rootprobe-companion-20261025-v4/MeoMeoRootProbe-companion-canary.apk`
(SHA-256
`50171090552c61fc11ae33760a4e39db44cfecf2799ea03224a5249a46698906`).
The bounded acceptance scope is a same-UID, cross-process companion canary:
the target was the probe's `:root_target` process, the target PID was distinct
from the caller, the fixed 32-byte marker was private and SecureRandom-backed,
and no game process, arbitrary address, arbitrary PID or cross-UID read was
tested.

Three native-consent cases passed. Allow once returned UID 0 and read the
target's intact 32-byte marker with matching marker and returned SHA-256
digests. Deny returned exit 125, did not attempt the canary read and returned
no digest. An untouched consent prompt expired with the exact daemon-expiry
reason, local command timeout false, no returned digest and no grant. The
initial Allow-once attempt also expired before the parent made a decision; it
is retained as failed/inconclusive evidence, while the explicitly approved
retry is the accepted Allow-once case. The per-case receipts are under
`QA/host036-normal-v2-20261024/Metrics-host046/rootprobe-v4-companion-acceptance-prep/`.

In the same boot, Play Store launched to its real sign-in surface. The
capture shows the Google Play logo and a **Sign in** button; no account login
or credential action was performed, so Store authentication is recorded as
`sign_in_required`, not as a signed-in result. The RootProbe package was then
uninstalled, RootManager reported no granted UIDs, Store remained installed,
and Home returned on the unchanged boot. The aggregate receipt is
`rootprobe-v4-companion-acceptance-final.json`, SHA-256
`f6c46bc84298faf5d8c7d16f26393d93b0f706902c13a761ba090d071821b844`.

This closes the bounded same-UID companion, native-consent and cleanup checks
for this disposable guest. It does not establish cross-UID access, arbitrary
third-party process memory access, game-process access, Play authentication,
device attestation, SELinux policy acceptance, or primary-instance rollout.

### 25 October: controls source repairs awaiting packaged runtime acceptance

Commit `f728769` routes named system controls through `key_named`, using the
typed values `GoBack`, `GoHome`, `AppSwitch` and `Power`. Existing aliases
are normalized; unsupported system names are rejected. Ordinary Android key
bindings retain their separate generic-key path. A named action emits once
on activation, with no duplicate action on repeated down, key-up or cancel.
The focused model and profile suites passed 21 and 9 tests respectively.
This code is newer than the running Host048 fixture and has not yet passed
the actual device/editor keyboard campaign.

The foreground watcher lifecycle repair and its follow-up (`4b9ce13`,
`eb519e3`) distinguish an unrelated events-buffer line from a malformed
foreground transition. Unrelated log events retain the current package;
an invalid authoritative foreground observation clears it. Stop and session
replacement invalidate old callbacks. Seven focused tests pass; a live
profile-switching campaign is still required on a packaged build.

The macro contact-frame repair in `44364e9` passed its pure helper and
coordinator tests. Independent review subsequently found cancellation/run
replacement and transport-error cleanup gaps. It is not accepted for
runtime promotion on those helper tests alone. Those lifecycle cases and
physical scroll/pinch trigger projection remain active implementation work.
Actual device input, cancellation, cross-window control placement and
gesture checks remain separate acceptance gates.


### 25 October: Host049 bounded editor and input results

Host049 (`8bcb315`) passed the actual unsaved Pinch Cancel reproduction that
crashed Host048. The editor returned to its empty state without replacing
the player or guest process. Actual empty/invalid, normal and keyboard
captures are retained. Physical Q recording, three paired Pinch cycles,
normal two-contact macro playback, Stop releasing a held pair, and a later
replacement macro were verified through Android MotionEvent receipts.
The owned receiver was then uninstalled after installed-APK hash checking.
See `Documentation/DisplayPerformance.md` and the isolated
`host049-controls-runtime-20261025` receipts for the exact scope and limits.

Later source repairs add bounded terminal touch/key recovery, report local
enqueue failure, retain unresolved macro input, and clear old input ownership
at a runtime-session boundary. Modified Command shortcuts defer to native
host handling, while key-up still releases a tracked guest key or contact.
Those repairs have focused tests; Host049 does not contain all of them.
Packaged runtime acceptance, native physical trackpad pinch, live drag
placement and the full window/gesture matrix remain separate gates. The
queued work is not closed by the normal-operation observations.

### 25 October: adaptive Home, native SystemUI and GPU0042 checkpoint

Home 0.9.22 was installed and captured in eight selected guest configurations:
light/dark appearance, 120–640 DPI, font scales 1–2, and a 225dp-wide portrait
viewport. The capture worker restored the original display size, density,
font scale and night mode. These are selected guest captures, not complete
host presentation or accessibility acceptance. The 400dp/font-scale-2 capture
still ellipsized Settings because an 80dp reference-cell cap selected four
columns. Home 0.9.23 replaces that cap with a font-aware geometry budget;
its platform-signed APK was built and installed in the fresh GPU0042 QA
guest. Six further actual captures separated font scale and light/dark
appearance, including the 225dp portrait case. The 400dp/font-scale-2 Home
uses three columns with complete Files, Play Store and Root captions in the
first visible row. The scrollable second row and all interaction/accessibility
states still need review. Narrow layouts retain three columns where 48dp
targets fit; complete long captions cannot be promised at a 225dp width with
200% text. The original restore report conservatively flagged the lexical
font setting change from 1.00 to 1.0; a same-boot reconciliation verified equal
numeric font scale and unchanged size, density and night mode. Its negative
history was preserved.

SystemUI surface runs R8 and R9 verified native notification, media-carousel,
volume and Quickstep Recents surfaces at the baseline metrics. R9 also
scrolled the native high-density camera permission dialog twice and activated
its Deny button. The retained high-density notification-shade capture is
blank despite existing notifications: this remains a production SystemUI
layout defect, not a completed visual check. A separate probe-app inset bug
allowed its own action to scroll under the status bar; probe 0.2.0 fixes that
test-app problem and has not yet had a live rerun. Existing Root and serial
console notifications make an empty-stack assertion inapplicable. Keyguard
is disabled in the observed guest, and long-press Power is configured for
Assistant; neither an off-screen black capture nor Home is accepted as a
lock-screen or power-menu result.

GPU0042 was compiled, signed, dependency-checked and packaged with the exact
two-file change and two added provenance records. The explicit QA-store CLI
install preserved the previous GPU0041 package and left the device catalog
and canonical package hashes unchanged. Host049 then refused the old QA
userdata upgrade because the historical IOSurface layer did not match its
bounded upgrade validator. That failure is retained; compatibility support
is being implemented without rewriting userdata. A separate fresh device,
created through the native manager, booted GPU0042. The engine mapped the
expected backend SHA-256
`df788ea5b67d9e26b22534a71018eacc15b34dbc55a1934c6422e72637d47d94`.
The 30-second lightweight GPU probe completed at 7,134 submissions, with ANGLE
Metal on the M3 Pro. Zero CPU pixel copies and zero Metal errors were
observed. The later observer completed 900.072046 seconds and all nine
workloads with stable player/engine/epoch and no observer failures. Six GPU
runs measured approximately 236–239 draw submissions per second and all
workloads reported zero GL errors. Engine footprint remained high (about
8.3–8.6 billion bytes); no RAM reduction is claimed. See the detailed bounded
result and evidence hash in DisplayPerformance.md. This does not establish
primary rollout, 240 FPS gameplay or physical 240 Hz presentation.

Host053 contains the tested source repair for streamed-hash autorelease
retention and the strict GPU0042 successor validator. The SDK 27 product
build passed; actual preserved-userdata upgrade, startup peak measurement and
new input/focus acceptance are in progress. The existing GPU0041 rollback
package and failed Host049 upgrade record remain preserved.

The compact SystemUI source now restores a single bounded Compose viewport
and scroll owner, with verified legacy-patch migration. The high-density blank
shade remains an actual defect until the new AOSP image is built and tested.
Resolved battery dimensions are fixed dp in the current guest, but actual
font-scale-2 captures still show an enlarged battery; source investigation
continues rather than treating resource lookup as visual acceptance.

### 25 October: Host053 preserved-data boot and cross-UID root acceptance

Host053 (`b17d64c`) regenerated the stopped per-instance app through the native
manager's Settings route, preserving device UUID
`35DFB36D-40D6-498A-BA16-C2CFC6D0AA85`. The existing userdata image and writable
qcow2 kept their inodes; normal boot rewrote the generated config.ini. The
old QA device booted GPU0042 without resetting its data. Engine PID 99582
mapped backend `df788ea5b67d9e26b22534a71018eacc15b34dbc55a1934c6422e72637d47d94`,
and the installed Home APK matched the platform-signed 0.9.23 input.
Shift-Command-A opened the native Controls Editor, and Down changed the
selected tool from Tap to Repeated tap with updated guidance. Actual empty,
normal and keyboard captures are retained. Live border-drag attempts did not
produce a measurable resize, so live-resize acceptance remains unverified.

The first 120 seconds of player sampling contained 473 measurements with a
maximum observed footprint of 212,190,264 bytes. A later vmmap summary reported
217.1M current and lifetime peak, compared with the earlier Host049's separately
recorded 4.5G lifetime peak. These are different runs and userdata histories,
not a matched startup A/B. Engine footprint on reused userdata was later
6,738,484,280 bytes; this further prevents attributing the fresh-AVD 8.4 GB
observation to the GPU backend alone. Receipts are under
`QA/host036-normal-v2-20261024/host053-upgrade-runtime-20261025`.

The owned cross-UID root fixture then passed on boot
`108df69f-7ce4-4ee2-b82e-2c89dfc66d90`, epoch
`DEFDF61F-AB52-486B-B58E-795F40FA033B`. A real MeoMeoRoot consent dialog
appeared and Allow once was activated. Requester UID 10155/PID 7964 obtained
su UID 0 and read exactly 32 authenticated canary bytes from target UID
10154/PID 7985. The returned marker digest matched, target identity remained
stable, streams closed and marker release was confirmed. Both exact run-owned
APK identities were then uninstalled and cleanup passed. The receipt is
`root-crossuid-host053-r5-20261025/run.json`, SHA-256
`94fcdae8f724abfc8a0057784bebf3aee54e094725369a446ec42d36d5c817c1`.
Earlier fixture failures remain preserved: omitted dumpsys signer metadata
blocked R3, and incorrect target JNI symbols prevented R4 from reaching su.
Neither failure was reported as a production root denial.

In that same boot, Google Play's unauthenticated sign-in screen rendered and
WindowManager focus belonged to com.android.vending. Actual host screenshots
of consent, result and Store are retained, with the boot-bound verification
receipt in `host053-root-store-sameboot-20261025`. This verifies the observed
root-consent/cross-UID canary path and Store launch in one session. Google
login, downloading, Play certification, Play Integrity and third-party or
game memory access were not tested by this fixture.

The captures also exposed a separate controls bug: the selected app-scoped
Pinch profile appeared on Home and unrelated apps. Source inspection traced
this to the arbitrary selected-profile fallback in ControlProfilesStore.
The fix and packaged app-switching regression remain active work; the root
and Store observations do not close that controls gate.

### Root manager search: bounded actual check

On the Host053 preserved-data session, physical host text input into the
Android Root manager's native search field was observed. `zzznoapps` produced
zero matching apps and the empty state; clearing and entering `play` produced
two matching installed entries, including Google Play Store. Matching includes
package names and UIDs as well as display labels. The query was cleared before
returning Home. The three actual host captures and receipt are retained under
`QA/host036-normal-v2-20261024/host053-root-search-20261025`. No grant/revoke
button was activated during this search check, and no full accessibility or
DPI/theme matrix is inferred from it.

### High-density native surfaces and profile follow-up

R12 completed with restoration after the inset-safe, half-viewport probe
scroll repair. At 640 DPI/font scale 2, the native notification permission,
media carousel, volume panel and Quickstep Recents were captured. The
notification-row check still failed: NotificationShade was focused, visible
and ready, and the owned probe icon appeared in the shelf, but no row with
its title/body was rendered. This is a shelf-only/collapsed representation,
not a wholly blank shade or a missing notification record. The next AOSP
image must be checked for this production layout defect; shelf icons are
not accepted as substitute notification rows.

Host054 showed that the app-scope fallback guard removed Pinch hints from
Home, but matching-app activation failed: the target was topResumedActivity
and three physical Q presses produced no touch receipt. Actual events used
wm_set_resumed_activity, which the old classifier ignored. Commit 63123a9
adds that canonical Android 16 event while preserving malformed-event and
epoch/generation fences. The packaged Host055 check below records the actual
app-switching result and remaining host-focus defect.

The first 10be6f8 AOSP finalizer attempt exited before compilation because
its migration validator rejected the historical predecessor patch filename,
although its SHA matched. Commit 030d27a accepts that one exact historical
path with the unchanged revision/source/hash checks. The failed job and old
receipt remain preserved; a new immutable retry is authorized.


### Host055 actual app scope and remaining keyboard focus

Host055 (`63123a9`) booted the same preserved QA userdata with engine PID
26524, epoch `29715521-8257-4FF9-9415-3E1F0B4D4F39`, boot
`55b6ab7f-9d6a-49b4-b6b7-8ebb5269af7e`. The exact owned TouchReceiptProbe
APK and UID 10150 were verified across the restart. Home had no Pinch hint;
resuming the exact target package activated the saved Pinch hint. Three rapid
physical Q presses produced two complete two-contact sequences; the third
was cancelled for both contacts when Home was activated. No contact remained
active. A Q press on Home did not add touch records to the old target.

After the Home toolbar action and a target hot resume, the hint returned but
a held Q produced no touch until the Android canvas was clicked. That click
produced its own single-contact down/up, followed by a complete mapped
two-contact Q sequence. App identity selection is therefore observed working,
while native keyboard-focus restoration remains an open defect. No physical
trackpad pinch, transport fault, or live-resize smoothness acceptance is
inferred from this check.

Actual Home/target/keyboard-state captures, MotionEvent JSONL and the
boot-bound `scope-runtime-receipt.json` are retained under
`QA/host036-normal-v2-20261024/host055-profile-scope-runtime-20261025`. The
owned probe was hash/UID-checked again, uninstalled successfully, and its
absence verified. Earlier Host054 negative evidence remains unchanged.


### Host056 actual Home keyboard-focus repair

Host056 (`1f914b3`) passed the exact Host055 focus reproduction on preserved
QA userdata. In boot `4fa65436-ff0c-4680-b97e-0b3cad8a4a13`, epoch
`C357954A-C455-4DA9-AD4B-2CFC71D881A8`, three physical Q holds of 0.5 seconds
produced three complete two-contact down/pointer-down/pointer-up/up sequences.
Two followed a host Home toolbar action and target hot resume, with no canvas
click between navigation and the key. Q on Home added no touch records to
the background target. All contacts were released. The exact owned probe
APK/UID was verified before uninstall, and package absence was checked.

The boot-bound receipt and actual target/Home/keyboard captures are in
`QA/host036-normal-v2-20261024/host056-focus-runtime-20261025`;
`focus-runtime-receipt.json` SHA-256 is
`8615a28945d7adfab9be2c89facebe5301ba78f65f2e36015df19e5ea795a7de`.
This closes the reproduced Home focus path only. Back/Recent/volume focus
branches have source tests but no separate runtime check; physical trackpad
pinch, transport faults and live-resize cadence remain open.

### Actual compact notification geometry

A further current-image diagnostic at 1600x900, density 640 and font scale 2
recorded AmbientState top padding 384px, stack top margin 159px, layout height
613px and stack end height 229px. The Root notification's collapsed height
was 406px, so it cannot fit above the shelf in that budget. At density 320
and font scale 1 in the same boot, the corresponding top padding was 192px,
margin 64px, layout height 772px and stack end height 580px. These are actual
dumps, replacing the earlier inferred internal top padding of 159px.

`QA/host036-normal-v2-20261024/host055-nssl-geometry-20261025` retains the
native SystemUI dumps and actual host capture. Existing notifications were
not cleared. Density and size were restored exactly; Android serialized the
restored font value as `1.0` instead of `1.00`, and numeric equivalence was
verified in the same fenced boot. Compact notification layout requires a
separate production adaptation; the QS viewport patch alone does not close
the row-visibility gate.


### 022 intermediate image: fresh boot and remaining battery defect

The exact 022 guest export was retrieved and verified against all 34 remote
inventory entries, then composed with the unchanged GPU0042 host backend.
The package manifest is `f4b73cc39feefad704c1aae2e2558f15f5613fb714db9ef4f80af05b94f02cd0`.
It was installed only in a fresh owned QA store, device
`76D61A97-F796-4949-A67F-D9ADF35C06CF`, not in the user's primary data.
The 8 GB request was correctly blocked by the storage preflight
(8425.49 MB available, 9830.40 MB required). Both apps were quit and their
absence verified before changing only this unbooted fixture to the supported
6 GB minimum. The 1.2 safety factor and engine policy were unchanged.

That QA boot completed with Host GPU, engine PID 54321, session epoch
`5495BD49-7028-4260-984C-EBDDD34FA278`, boot
`33442d59-5cb1-40b2-8ed1-c5c990ba1de2`. Home 0.9.23, Root 0.5.10, the root
daemon, and the Play Store package were observed. Shell `su -c id` returned
UID 0; this is not a new app-consent or Google sign-in acceptance test.

Actual host captures at 320 DPI/font scale 1 and 640 DPI/font scale 2 expose
a remaining disproportionate battery enlargement. Recreating only SystemUI
on the same fenced QA boot did not remove it. The 022 battery source patch
is therefore **not runtime accepted**. The shade still showed shelf icons
without readable notification rows at the high profile; this intermediate
image does not contain the later compact notification height/width fixes.
The native IOSurface capability remains false in package metadata and was
selected explicitly for QA; this is not a production-default acceptance.

Evidence is retained in
`QA/host056-gpu0042-022-battery-20261025`, including the actual captures,
SystemUI dumps, fixture repair/space receipts and process-recreation record.
Commit `6576ac6` adds the separately typed compact notification-width patch
and fixes packaging helper hash contracts. Its next immutable AOSP build
remains a candidate until the corresponding runtime matrix passes.


### Host057 / fresh 022: consented cross-UID memory and Store

The owned cross-UID fixture passed again on the fresh 022 guest with
Host057, epoch `AEC06F31-D0A6-4D18-8B2C-24D3A0D35E58`, boot
`4a32c262-168a-4616-a103-43731bdb0d65`. The normal MeoMeoRoot consent
dialog appeared automatically. A physical host click selected Allow once.
Requester UID 10152 / PID 4703 reached `su` UID 0 and read the authenticated
32-byte marker owned by target UID 10151 / PID 4724. The marker digest,
Binder peer and post-read identity matched. Both exact owned APKs were
uninstalled and cleanup was clean.

The receipt at
`QA/host056-gpu0042-022-battery-20261025/root-crossuid-host057-fresh-022-20261025/run.json`
has SHA-256 `50d9f1f97e2140abc50bf680420107305702e6c3c3011f3b3c51cfbe2339c517`.
Play Store then opened its real sign-in screen in the same boot while the
root daemon remained active. Store had updated itself to its signed split
APK installation in `/data/app`; absence of the original product APK basename
is not evidence that Store vanished. No Google account login, download,
certification, Play Integrity or third-party/game memory acceptance is claimed.

### Host057 serial and resize findings remain open

The saved serial reached the actual QEMU command as
`-android-serialno MEOMEO-QA-76D61A97F796`, but both `ro.boot.serialno` and
`ro.serialno` still returned the generated default `EMULATOR37X2X10X0`. The
engine log also printed that default in `androidboot.serialno`. The serial
feature remains staged, not observed working; passing the option is insufficient.

One real idle corner drag changed the host frame from 715x491 to 591x422
points. Native Zoom then fitted it to 1512x940, and guest orientation changes
produced tight landscape and portrait canvases in actual captures. Three
subsequent Sky drags during a 120-second GPU workload incremented native
resize begin/end counters but did not change geometry; another idle drag
also had no geometry effect. These gestures are therefore inconclusive for
smooth live-resize cadence and do not establish a GPU-specific resize defect.
The 1,266-sample observer retained zero Metal errors, unavailable drawables,
exhausted retries, CPU pixel copies or staging bytes. The GPU workload
completed with 233.41 Java draw callbacks/s and zero GL errors; it is not a
game/scanout FPS result. Exact probe ownership and uninstall were verified.
Evidence is in `host057-serial-geometry-runtime-20261025` under the same QA root.

Host057 remains a build candidate from `997f7a8`; its original focused tests
failed compilation at an ambiguous `.nan`. A later test-only derived attempt
and the authoritative `5cde94d` correction use `CGFloat.nan`. Commit
`f794561` fixes the asynchronous diagnostic-writer test wait and adds bounded
incoming/upstream/adjusted resize proposals. The selected visibility and
geometry diagnostics tests passed 16/16 after that source change; the
Host057 frozen artifact is not relabelled as having those later fixes.
The GPU0042 review still requires follow-up on execution/restart identity
and metric binding before a production acceptance receipt can be issued.


### Host058 resize proposals and fresh 022 surface baseline — 25 October 2026

The exact `f794561` Host058 artifact was launched against the owned B22 QA
instance with the existing 022 Android image. Two actual Sky corner drags
changed the native frame from 1384 × 867 to 827 × 555 and then 1076 × 695
points. The diagnostic recorded two incoming proposals, zero upstream
delegate adjustments, and two aspect/chrome policy adjustments. The Android
display remained 1600 × 900. The inspected after-second-drag host capture
showed the guest canvas meeting the toolbar and footer without visible
letterboxing. These observations are retained in
`QA/host056-gpu0042-022-battery-20261025/host058-resize-proposals-20261025/`
and `actual-resize-observation.json`. Each scripted drag produced only one
proposal; continuous pointer-drag cadence and perceived smoothness were not
measured. Prior no-op scripted drags are therefore not evidence that GPU load
caused the resize policy to freeze.

The current SystemUI baseline campaign uses the same session, private ADB
endpoint and owned signed probe. It separately captures baseline 320 DPI /
font 1 and high 640 DPI / font 2 native surfaces. The high profile still
fails the visible notification-row readiness check on 022; the new battery
and compact-shade source patches must be built and checked before this is
closed. Disabled keyguard, assistant long-press power policy and an already
granted notification permission are recorded as inapplicable or incomplete,
not successful visual captures.

The 4cc4162 cached build migrated the old battery source and archived its
receipt successfully, then failed before Ninja on a malformed compact-width
patch hunk header under GNU patch. The original failed stage and receipts
remain preserved. No image was exported from that attempt. The following
source correction must retain zero-fuzz patch validation and exact patch
hashes; a local source test alone is not an Android build result.


### Permission reachability, text fit and input-route isolation — 25 October 2026

On the unchanged 022 guest, a fresh owned camera-permission dialog at
640 DPI / font 2 exposed its native scroll container. Two bounded gestures
derived from that current container revealed all three decision controls.
The after-scroll screenshot still shows a real independent defect: the
uppercase `WHILE USING THE APP` label wraps and its second line is clipped
inside a fixed 40dp expressive button. Reachability and internal text fit
therefore remain separate gates. The observations and exact input script
method are retained under B22
`host058-permission-scroll-reachability-20261025`. The first diagnostic sent
Deny and restored the fixture, but did not independently poll the post-decision
permission state before Home/uninstall; it is not a full functional decision
acceptance. The permanent runner in `ce92be4` now adds that permission-state
and caller-resume gate and re-fenced native scrolling.

Direct authenticated gRPC isolation on engine PID 81776, boot
`5e57baf0-7836-452c-864c-03aec67d053d`, observed Quickstep Recents after both
named unary and named stream AppSwitch. Numeric evdev 580 did not reproduce
that behavior. The proposed numeric route was reverted; source now retains
the named route and a regression test. The direct results, unchanged bridge
script digest and no-secret diagnostic script are in
`host058-input-route-isolation-20261025`. The AX toolbar action did not
observe Recents during a bounded foreground trace. Physical coordinate
activation returned `noWindowsAvailable` even though AX and screenshots
remained available. This does not establish a SwiftUI toolbar defect; actual
pointer acceptance remains pending and must not be replaced by the direct
gRPC result.

The current 1ae9342 Android finalizer was launched as PID 116224 on Azure
after validating the exact uploaded width patch/helper hashes. It passed
preflight and entered Soong/Ninja. It is an intermediate image: later Home
0.9.24, update-guard and permission-button changes need the following frozen
product build. Earlier eac3538 and 4cc4162 pre-Ninja failures remain retained.

### Subsequent build, navigation and memory observations — 25 October 2026

The 1ae9342 intermediate build has now completed and its export was retrieved.
All 35 inventory files matched their full hashes, with no missing, extra or
mismatched export files. The export remains build-only evidence; the following
combined product build must include Home 0.9.24, Root 0.5.11 and the native
permission-button text-fit resources before rendered acceptance.

A later native AX retry on the unchanged Host058 observed Home after the
toolbar Home action, then Quickstep Recents in eight consecutive activity
samples after the toolbar Recent Apps action. The actual Mac screenshot also
shows the rendered Recents surface. The same epoch and engine PID were retained.
These observations are in B22 `host058-native-recent-button-retry-20261025.json`
and its screenshot. They supersede the earlier inconclusive toolbar attempt
for this bounded action; no cause is assigned to that earlier discrepancy.

The engine memory snapshot records a physical footprint of about 6.4 GiB,
including guest shared memory and graphics allocations, despite a much lower
RSS in the earlier process listing. The Mac is also using substantial swap.
This snapshot is retained as `engine-vmmap-summary-20261025T0210.txt` in the
Host058 resize record. It is not a matched before/after memory comparison and
does not demonstrate a memory reduction.


## MuMu-inspired source-recovery checkpoint — 30 October 2026

The installed host checkpoint is `d20dda2`, build `2026103002`. It is installed
at `/Applications/MeoMeoPlayer.app` with the production Android image and
userdata unchanged. Its typed-Mac key routing fix passed
four focused `AndroidInputKeyPolicyTests`, 25 `ControlContactCoordinatorTests`
and four `DisplayBridgeInputTests`. The IME evidence remains limited to
committed text and clipboard behavior. The display watcher now has one
epoch-fenced automatic retry, and both that automatic path and manual Reconnect
Display were observed. A bounded native resize grew the canvas to `846×565`
and shrank it to `746×509` with a tight canvas; continuous drag cadence and
input-to-present latency remain unmeasured.

The paired V5 GPU-240 copy/no-copy workload is complete: four 120-second runs
per condition, 10-second warmups, 551 host observations per condition and no
run failures. Copy measured 214.726 guest draw-entry callbacks/s with
`glFinish` wall-completion p50/p95 2.251/3.553 ms; no-copy measured 212.641
callbacks/s and 2.418/3.698 ms. GL errors were zero in both conditions, and
strict active host windows retained 492 rows over 492.773/491.471 covered
seconds. Player CPU p50/p95 was 8.500/10.300% versus 10.900/13.045%; player
RSS was 89,600/94,807.2 KiB versus 113,160/117,278.4 KiB. QEMU CPU p50/p95
was 189.700/212.200% versus 202.150/217.790%; QEMU RSS was
452,264/1,028,518.4 KiB versus 468,704/1,052,315.2 KiB. Allocation/staging
gauges were 17,280,000/5,760,000 bytes in both conditions, with
dropped/coalesced deltas 9 versus 17 and errors zero. Measured-window Metal
deltas (received/uploaded/submitted/completed/draw-attempts) were
27,601/27,591/27,381/27,381/27,388 for copy versus
26,795/26,778/26,118/26,120/26,122 for no-copy.

Sampled physical footprints were current values rather than peaks: player
p50/p95 was 226,247,784/226,542,696 bytes versus 233,522,304/233,751,680;
QEMU was 9,062,031,760/9,088,410,000 versus 5,295,880,252/5,324,855,344.

The results are sequential, observational and unrandomized. Both guest
Surface/View configurations were 1600×900, but retained host screenshots were
1540×1046 for copy and 1412×972 for no-copy, and the observer did not retain
per-sample drawable/window bounds. Resource differences are therefore
descriptive and do not justify causal CPU/RAM attribution or promotion. Both
conditions recorded `presented=0` with `presentedTimeZeroCount` equal to the
presented-callback count (27,383 and 26,120 respectively); physical
present/scanout timing is unavailable. Active no-copy bind/fallback fields were
not captured by the observer, so post-run snapshots are excluded. The
no-copy path remains default-off pending root review, and the bridge
MMAP-to-owned-frame copy still happens before ACK. The local Metal SDK documents
`presentedTime` as host time on screen and returns zero when a frame is not
presented or is skipped; callback delivery alone is not scanout evidence.

V7 AOSP-only and private Google artifacts reached build success. The AOSP
runtime candidate was rejected for a first Recent Apps transition after
configuration changes, enlarged Quick Settings tile clipping, and boot-time
SystemUI/Phone ANRs. Fresh source fixes address configuration preload
readiness and unbounded tile-content measurement; a new image is being built.
The retained boot diagnostic caught SurfaceFlinger waiting while RenderEngine
primed shader caches, with the pinned WMS implementation holding its shared
window lock across the synchronous call. A separate boot-lock repair and
fresh no-ANR acceptance are required before image promotion. Shader priming
and Host GPU remain enabled.

The child Stop lifecycle fence passed 19 tests and an actual child Stop now
reaches Stopped in the manager. Explicit reviewed-input installation passed
43 focused tests with one optional skip and preserves rollback of the package
and sidecars. The signed bundled CLI was verified in the installed host app.
A fresh final-image input/restart proof, 900-second health observation,
private Google upgrade, legal AOSP packaging and the alpha.3 release remain
pending. See [the update record](MuMu-Inspired-Update-20261030.md).


### Compact QS viewport and boot checkpoint — 30 October, 08:23 UTC

The V8 native Recent Apps failure is retained as guest-side evidence: the
TOGGLE reached Quickstep and timed out while Browser kept focus. The V4
readiness guard sits after the visible-recents log inside the hidden-recents
path; that log alone does not prove an animation started. V5 must reconcile
pending configuration state across rapid updates and expose bounded dump
diagnostics before fresh runtime validation.

The compact QS source now uses 4dp top/section gaps and a 48dp brightness
control below h400dp, restoring regular spacing above that threshold. The
actual first visible target still requires a fresh rendered V10 check. Native
QS acceptance now intersects ancestor scroll viewports, so a clipped tile
cannot pass based on its logical bounds. Nine hierarchy tests passed; 140
SystemUI and 31 packaging/provenance source tests passed.

V9 includes the reviewed WMS lock repair. A diagnostic retry completed root,
Host GPU/ANGLE Metal, Home/Browser/Recents/rotation and DPI 120/320 checks
without target ANRs, then correctly rejected DPI 640 Quick Settings. The run
failed overall, took 193 seconds and is not final 900-second acceptance. Its
first launch failed before QEMU at the source ADB version timeout. The
86-library cold dyld startup remains a separate engineering investigation.

The installed app remains build 2026103002; production Android/data remain
GPU0046. V10 build, final input/restart proof, private Google upgrade and
alpha.3 publication remain pending. Owned V6/V7 QA cleanup preserved logs,
configuration and provenance and measured 834.60 MiB reclaimed immediately.

## Current checkpoint — 31 October 2026

The current host checkpoint is Host3116, build `2026103116`, from
`3a113d28608daaf5807a18767f5678b3b736cd42`. Its install receipt,
codesign validation and staged source bundle are recorded at
`Q/host3116-install-receipt.json`; the focused receipt at
`Q/host3116-build/host3116-focused-tests-receipt.json` records 71 tests passed
with zero failures. Host3115's actual V18 120-second run remains a bounded
diagnostic: the verified correlation report records 4,581 positive
`presentedTime` values (53.30%) and 4,014 zero values (46.70%) out of 8,595,
with positive presentations about 38.2 callbacks per second under load and
one paired pause/unpause transition per timing record. This does not establish
physical refresh, game FPS, long acceptance or a default display-mode change.
IOSurface CPU-copy, staging and error counters were zero; native transport
remains opt-in and MMAP remains the default. Host3116 continuous display-link
mode is default OFF, and its predeclared A/B was not completed (A1 was attempted and excluded after a pre-workload Home ANR). The A1 run was
excluded before workload comparison after a pre-workload Home input-focus ANR;
`Q/host3116-ab/A1/excluded-anr.json` records the 5-second
`FocusEvent(hasFocus=true)` timeout and no ANR waiver.

Host3113's two 120-second, 128-iteration asynchronous GPU workloads also
completed with constant player/session identity and zero GL errors. The same
host run hid with Cmd-H, reopened the child, used native Home, and completed
four native rotations back to landscape with the player alive and zero Metal
errors. The native Controls OFF → Save → open editor → Down selected Tap →
Tab → Done probe preserved `keyMappingEnabled=false` without profile
modification. Physical controller, trackpad pinch and physical IME behavior
remain untested.

The V19 runtime rejection at the DPI-640 Quick Settings gate and the V20
precompile/patch-validation failure remain historical negative evidence. The
V21 AOSP-only Azure run
`5e7a8526-04a1-4f84-89ad-674f6d62bc3a` completed with remote result `PASSED`
and no Google bundle. The subsequent local clone-delta package passed with a
204-file `system.json` manifest (SHA-256
`6d7d20fcdc695e6ea54ea95c25fcf0cf2428e719549e171024406ad91a9c459c`). The
composition/f91-derived candidate passed its native pipeline (result
SHA-256
`f4f5f04eb147d87c1db8e66033b4c2523e13782d7e9b4def52898d68cc9436b5`), and
the GPU0046 candidate manifest is SHA-256
`caf8f1497199351b616d802b7c6734c937db6d83343bc06aa899dd1953e5bbc0`.
The full-OS plan-only stage passed against the actual Host3113 harness. Fresh
V21 root acceptance was then rejected after 181.019 seconds at DPI 640 Quick
Settings: root UID 0, ANGLE Metal, browser/navigation, DPI 120/320 and the
zero ANR begin/end gate passed, owned-runtime cleanup exited 0, and 900-second
health was not reached. The tile measured raw 57 dp at `[64,464,784,692]`,
but its parent clip bottom 660 left 49 dp visible; the 72 dp natural-size
patch did not resolve the defect. Recents settled as two left-stacked cards
with x envelope 254..772 (center about 513 versus display center 800); the
assessment is
`Q/native-v21-root-acceptance-20261031/recents-balance-defect-assessment.md`.
V21 promotion remains off/rejected. The latest V21 Quick Settings/font-scale
1.0 DPI 640 acceptance also failed; the Quick Settings fix remains pending.
Recents source candidate `b403b7f` is source-approved with 14 focused tests and
no runtime validation. V22 Quick Settings/Recents source work is in progress.

MMAP remains the default display path; IOSurface, CAMetalDisplayLink and
timing diagnostics are explicit opt-ins. The old-bundle/rbuild cleanup
preserved production Google/user data, the current Host3116 app and the latest
Host3115 backup. Its deletion receipt at
`Q/cleanup-receipts/AppBuild-old-bundles-and-rbuild-20261031/deletion.json`
records an immediate observed available-space delta of 859,770,880 bytes;
manifest clone totals are accounting, not a claim of physical space
reclaimed. The latest direct `df -k` reread at `2026-10-31T15:18:28Z` reports
32,961,108 KiB available on `/System/Volumes/Data`. No fresh cold-boot gate
was run; the documented
fresh 8 GiB userdata gate still requires 9.6 GiB free and is not waived. No
additional VM, GUI or cloud validation was run for this documentation update.

### V18 rendered/runtime result — 31 October 09:11 UTC

V18 package creation exited 0 after all 59 product rows were verified. Its
original selected XCTest passed in 1111.071 seconds, with root UID 0, ANGLE
Metal, 900 health seconds/180 samples, no target ANRs and owned runtime
removed with exit 0. The exact package system.json is
`70de6f0f491612322800a3c0a33fe0fc252ec9c662a57c71e07a8769481e5448`.
Runtime `pm art dump com.android.phone` reports TeleService `status=speed`,
`reason=prebuilt`.

Rendered acceptance remains rejected: Home truncates scaled captions and
Quick Settings clips a 72dp tile to 49dp behind the fixed footer at DPI 640
with font scale 2.0. The former hierarchy gate's 48dp interaction floor
accepted the latter; it did not establish full content visibility. Home fix
`ada793e` has 27 focused checks and a local APK build passing. QS measurement
and bounded scroll/reveal acceptance are in progress for the next image.

A new separate native IOSurface lifecycle diagnostic uses the same V18
package, fresh QA userdata, 900 seconds, host3108 resources and the pinned
0cf native harness. It does not instantiate the GUI Metal consumer. No native
transport promotion or installation follows from the system smoke alone.
Input recovery fix `a04eadd` passed five focused state tests and was pushed
to the private default branch; installed host3108 remains unchanged.

### V18 native display and V19 source checkpoint — 31 October 09:43 UTC

The separate V18 native lifecycle test passed in 957.126 seconds, including
900.036 seconds of system-surface workload. It received 4,250 IOSurface frames,
recorded zero transport errors and zero acknowledgement failures, and removed
its owned runtime with exit 0. Producer observations retained
`cpu_readback_bytes=0`, zero fence failures/timeouts and three bounded
17,280,000-byte surface slots. One producer GPU blit remains. This test did
not instantiate the GUI Metal consumer and does not establish physical FPS.

A separate host3108 GUI QA session now renders V18 through IOSurface. The
actual first Home capture and Metal metrics report texture import/presentation,
`actualUploadMode=iosurface`, zero CPU pixel-copy bytes, zero staging bytes and
zero render errors. At this 09:43 checkpoint, input and moving-workload
validation were still pending; the later host3110 record below supplies those
bounded observations. This diagnostic is not native-transport promotion or
V18 visual acceptance.
Production Android and data remain unchanged.

The next source candidate repairs Home's font-aware column promotion and
QS pager intrinsic-height measurement. The compact-QS helper now migrates the
exact archived V18 four-file state and receipt, rejects mixed states and
passes a real-source migration/idempotency replay. The hierarchy gate rejects
the actual 49dp-visible/72dp-raw V18 tile and permits one observed scroll-only
reveal with changed bounds and a fresh rendered frame. Display-clipped and
malformed candidates cannot request that recovery gesture.

Source verification: 352 GuestOS tests (six skips), 281 managed packaging tests
(one skip), and 13 focused QS hierarchy tests passed. The macOS 27 policy check
passed for 36 host Swift files. These are source gates; the next image still
requires a build and actual rendered/runtime validation. Home release identity
is 2026103101 / 0.9.29. Host3109 is a build candidate, not installed acceptance.

### Native GUI input and pinch correction candidate — 31 October 10:09 UTC

The isolated host3108/V18 GUI session completed two 120-second asynchronous
GPU samples with zero probe GL errors and unchanged session identity. Android
onDraw callback throughput was 221.975 Hz and 208.275 Hz; the concurrent host
Metal presentation interval median was approximately 16.6667 ms. These are
different measurements and do not establish 240 physical FPS or game FPS.
The IOSurface host path recorded zero CPU pixel-copy/upload/staging bytes.

A real EditText/TextWatcher probe verified ASCII keys, exact Unicode clipboard
paste (Vietnamese, combining mark, Han characters and emoji), finite single
contact down/up, and visible outer scrolling from the host wheel action.
Synthetic Unicode typing lost the same characters in an ordinary native host
TextField, so that tool action cannot validate a real IME composition session.

The actual keyboard-bound pinch exposed two contacts without any MOVE event.
The host correction candidate now starts at the configured radius, advances
both stable contacts toward the saved scale over 180 ms using existing bounded
scheduler deadlines, and releases the current pair on key-up/cancel. Its
endpoint uses absolute time and anchored ticks, avoiding zero-delay or
post-end floating-point wakes. Thirty-five focused control tests pass.
At this 10:09 checkpoint, corrected guest MOVE delivery remained pending; the
later host3110 runtime record below verifies six guest MOVE samples.

Host3110 also records optional native Metal layer/screen pacing metadata in
the existing diagnostics. This observation-only change does not alter vsync,
frame pacing or drawable ownership. Two metadata serialization checks and the
macOS 27 static policy pass; at this 10:09 checkpoint actual layer-state
capture remained pending and is recorded by the later host3110 run below.

### Host3110 actual input verification and pacing A/B — 31 October 10:29 UTC

Host3110 was installed with a strict-signature check and a preserved host3108
backup. Its isolated GUI probe received six real Android two-pointer MOVE
samples, stable guest pointer IDs 0/1 (host planner IDs 2/3), increasing finger
separation, finite coordinates, then pointer-up/up. This accepts the reproduced
keyboard-pinch movement defect. Physical trackpad pinch remains unexercised.
Plain keyboard mode delivered the full ASCII marker/alphabet/digits, and
Unicode paste retained exact Vietnamese/combining/Han/emoji text. The P-bound
game action intentionally consumes P; a later focus/typing transition while
mapping is enabled remains under investigation rather than an ASCII-bridge
repair claim.

The actual Metal layer snapshot reports vsync enabled, three drawables,
transaction presentation disabled, MTKView preferredFramesPerSecond 60, and
screen maximumFramesPerSecond 120. These are configuration/capability facts,
not proof of the cause of the observed 60Hz presentation cadence. The next
host candidate adds an opt-in `MEOMEOPLAYER_METAL_PREFERRED_FPS=60|120`
diagnostic, capped to the observed screen maximum; absent/invalid input leaves
the existing default untouched. Five focused policy/metadata tests pass.
A paired runtime workload is still required before changing a default.

Apple documents the redraw preference and its default at
https://developer.apple.com/documentation/metalkit/mtkview/preferredframespersecond
and display-synchronized presentation at
https://developer.apple.com/documentation/quartzcore/cametallayer/displaysyncenabled.
No vsync disable, display-link replacement, software renderer, or physical
240FPS claim follows from this diagnostic.

### Follow-up outcome — 31 October 2026

The earlier checkpoint paragraphs retain their observation-time status.
Subsequent bounded receipts update the current outcome: the V18/3111
native-19 diagnostic with the held lease passed. Two independent GUI launches
on the final image remain a separate proof requirement. The installed host3112
opt-in CAMetalDisplayLink diagnostic is rejected after an actual
`CAMetalLayerInvalidOperation` during orientation-transform clear and a
subsequent SIGSEGV. Host3113 commit `2a88518` is retained as the preceding
build; its source-approved mode barrier and same-generation invalidate fence
passed 62 focused tests. Host3115 from
`01cdf8f5641d84c46b23978402a2103c3647a3cd` is the preceding installed host,
with its receipt and validator results under `Q/host3115-build`; 66 focused
tests passed, including the `f341ac0` timing correlation coverage. Its actual
V18 120-second run completed measurements with constant player/session
identity. Host3116, source commit
`3a113d28608daaf5807a18767f5678b3b736cd42`, is now installed; its focused
receipt records 71 tests passed with zero failures. The Host3115 correlation
report records 53.30% positive and 46.70% zero `presentedTime` values out of
8,595, with positive presentations about 38.2/sec under load and one paired
pause/unpause transition per record. This is diagnostic evidence only.

The actual Host3113 V18 QA boot used epoch
`21132864-3545-4552-B4ED-CCC179539C97`, engine PID `75300` and player PID
`75274`; Home was visible through IOSurface. Initial Metal metrics recorded
zero CPU pixel-copy bytes, zero staging bytes and zero errors, with the display
link enabled at a 120 FPS preference and a 120 FPS screen maximum. Cmd-H hid the
instance with zero errors; reopening the child, using native Home, and applying
four native rotations returned to landscape with the same player alive and zero
Metal errors. The native Controls OFF → Save → open editor → Down selected Tap
→ Tab → Done without profile modification probe passed with
`saved_key_mapping_enabled_after_done=false`. Physical controller, trackpad
pinch and IME behavior remain untested. This is not performance acceptance or
a physical 240 FPS result.

Host3113's two 120-second, 128-iteration asynchronous GPU workloads completed
with constant player/session identity and zero GL errors; their guest
`draw_entry_hz_scheduled` rates were 231.875 Hz and 214.517 Hz, with
`performance_judgment=not_evaluated`. Host3114's separate 120-second timing
run with a 10-second warmup also completed with
`performance_judgment=not_evaluated`. Its post-workload IOSurface metrics
recorded zero errors, zero CPU pixel-copy bytes, zero staging bytes, 7,656
presented frames, 7,648 unique-content frames and a 16.6667 ms median
presentation interval. The timing analysis retains a 600-sample ring: 581
samples overlap the requested workload, 577 reach sequence
admission/submission/GPU completion, and 43 contain `mainRearmAt`.
`mainRearmAt` is recorded only when completion observes ready work and calls
the existing main-thread rearm helper, so the 43 count is conditional rearm
coverage, not a claim that the other samples were incomplete. The timing
addendum (`Q/host3114-displaylink/timing-analysis/timing-addendum.md`)
compares the roughly 120 Hz target/callback schedule with valid presentation
intervals centered at 16.667 ms (roughly 60 Hz); it does not establish
scanout. This remains diagnostic evidence, not a physical 240 FPS
or long final-image acceptance result. Host3115's actual V18 120-second run
then completed with constant player/session identity and
`measurements_completed=true`; IOSurface CPU-copy, staging and error counters
were zero. The verified correlation report records 4,581 positive and 4,014
zero `presentedTime` values out of 8,595, with positive presentations about
38.2/sec under load and one paired pause/unpause transition per record. This
remains diagnostic evidence only.

The V19 AOSP runtime was rejected at the DPI-640 Quick Settings gate. The
private Google V19 build terminal succeeded, but its product was not
downloaded, packaged, or adopted, so promotion remains blocked. The V20 AOSP
build failed in the precompile/patch-validation stage because the legacy V19
migration metadata did not bind the recorded V18 predecessor. The V19 strict
fix at `586` has 292 Packaging tests and 19 Quick Settings tests passing, with
one skip in each suite. V21 AOSP-only run
`5e7a8526-04a1-4f84-89ad-674f6d62bc3a` completed its Azure terminal with
remote result `PASSED` and no Google bundle. The subsequent local clone-delta
package passed with a 204-file `system.json` manifest (SHA-256
`6d7d20fcdc695e6ea54ea95c25fcf0cf2428e719549e171024406ad91a9c459c`) and
distribution audit SHA-256
`7fa9d1329a804cc76744e511bdd3b301221b4dac210fe0e3cc17eb165d2b0e47`, with
zero Google APKs and accounts. The composition/f91-derived candidate passed
its native pipeline (result SHA-256
`f4f5f04eb147d87c1db8e66033b4c2523e13782d7e9b4def52898d68cc9436b5`), and
the GPU0046 candidate manifest is SHA-256
`caf8f1497199351b616d802b7c6734c937db6d83343bc06aa899dd1953e5bbc0`.
The full-OS plan-only stage passed against the actual Host3113 harness. Fresh
V21 root acceptance was then rejected after 181.019 seconds at DPI 640 Quick
Settings: root UID 0, ANGLE Metal, browser/navigation, DPI 120/320 and the
zero ANR begin/end gate passed, owned-runtime cleanup exited 0, and 900-second
health was not reached. The tile measured raw 57 dp at `[64,464,784,692]`,
but its parent clip bottom 660 left 49 dp visible; the 72 dp natural-size
patch did not resolve the defect. Recents settled as two left-stacked cards
with x envelope 254..772 (center about 513 versus display center 800); see
`Q/native-v21-root-acceptance-20261031/recents-balance-defect-assessment.md`.
V21 promotion remains off/rejected. The latest V21 Quick Settings/font-scale
1.0 DPI 640 acceptance also failed, and the Quick Settings fix remains
pending. Recents source candidate `b403b7f` is source-approved with 14
focused tests and no runtime validation; V22 Quick Settings/Recents source
work remains in progress.

The P-bound action intentionally moves guest focus; after refocus, the exact
ASCII probe passed. MMAP remains the default display path; IOSurface,
CAMetalDisplayLink and timing diagnostics are explicit opt-ins. Physical 240
Hz, physical controller/trackpad pinch, and physical IME composition remain
unclaimed. The old-bundle/rbuild cleanup preserved production Google/user data,
the current Host3116 app and the latest Host3115 backup. Its deletion receipt
at `Q/cleanup-receipts/AppBuild-old-bundles-and-rbuild-20261031/deletion.json`
records an immediate observed available-space delta of 859,770,880 bytes;
manifest clone totals are accounting, not a physical-space claim. The latest
direct `df -k` reread at `2026-10-31T15:18:28Z` reports 32,961,108 KiB
available on `/System/Volumes/Data`. No fresh cold-boot gate was run; the
documented fresh
8 GiB userdata gate still requires 9.6 GiB free and is not waived.
