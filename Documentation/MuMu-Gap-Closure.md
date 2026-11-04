# MuMu comparison and implementation status

This record tracks the gaps identified by the 26 October 2026 inspection of
MuMuPlayer Pro 1.9.2, build 1009002000, and the subsequent MeoMeo work.
The original comparison is version-bound. A symbol found in MuMu is evidence
that code was shipped, not that the inspected session exercised it.

## Current candidate: 31 October 2026

### Latest bounded outcome — 31 October 2026

The V18/3111 native-19 diagnostic with the held lease passed its bounded
lifecycle/display workload. Host3113's two 120-second, 128-iteration GPU
workloads also completed with constant player/session identity and zero GL
errors. Host3114 completed a separate opt-in timing diagnostic. These are
bounded diagnostic passes only; they do not promote native transport,
establish final-image acceptance, or establish physical 240 FPS.

The installed host3112 opt-in CAMetalDisplayLink diagnostic is rejected. The
actual run hit `CAMetalLayerInvalidOperation` while clearing an orientation
transform and then produced a SIGSEGV. Host3113 commit `2a88518` was the
preceding build; its source-approved input changes included the mode barrier
and same-generation invalidate fence, with 62 focused tests passed. Host3115
is the preceding installed build; Host3116 is the current build and its
71-test result is recorded below.

The actual V18 QA boot used epoch `21132864-3545-4552-B4ED-CCC179539C97`,
engine PID `75300` and player PID `75274`. Home was visible through IOSurface.
Initial Metal metrics recorded zero CPU pixel-copy bytes, zero staging bytes
and zero errors, with the display link enabled at a 120 FPS preference and a
120 FPS screen maximum. The bounded Cmd-H check hid the instance with zero
errors; reopening the child, using the native Home action, and applying four
native rotations returned to landscape with the same player alive and zero
Metal errors. The native Device Settings Controls OFF → Save → open editor →
Down selected Tap → Tab → Done without profile modification probe passed with
`saved_key_mapping_enabled_after_done=false`; its receipt is
`Q/host3113-displaylink/controls-disabled-done.json`. These are lifecycle and
state checks, not performance acceptance. Physical controller, trackpad and
IME behavior remain untested.

The Host3113 workload summary records guest `draw_entry_hz_scheduled` rates of
231.875 and 214.517 Hz, with `performance_judgment=not_evaluated`; these are
guest draw-entry measurements, not host presentation or physical-FPS rates.
Host3114's 120-second opt-in timing run, with a 10-second warmup, completed
with `performance_judgment=not_evaluated`. Its post-workload metrics recorded
IOSurface transport, zero errors, zero CPU pixel-copy bytes and zero staging
bytes, 7,656 presented frames and 7,648 unique-content frames, with a
16.6667 ms presentation interval median. The timing analysis retains a
600-sample ring: 581 samples overlap the requested workload, 577 reach
sequence admission/submission/GPU completion, and 43 contain `mainRearmAt`.
`mainRearmAt` is recorded only when completion observes ready work and calls
the existing main-thread rearm helper, so the 43 count is conditional rearm
coverage, not a claim that the other samples were incomplete. The timing
addendum (`Q/host3114-displaylink/timing-analysis/timing-addendum.md`)
compares the roughly 120 Hz target/callback schedule with valid presentation
intervals centered at 16.667 ms (roughly 60 Hz); it does not establish
scanout. IOSurface recorded 12,697 frames, 12,696 acknowledgements
and zero acknowledgement failures, alongside 1,138 timeouts and 811 no-frame
responses. None of these measurements establishes physical 240 FPS or long
final-image acceptance. Host3115 from
`01cdf8f5641d84c46b23978402a2103c3647a3cd` was the preceding installed host;
its 66 focused tests include the `f341ac0` drawable `presentedTime`
correlation coverage, and its 260-file host source inventory was unchanged
during the build. The actual V18 120-second run completed with constant
player/session identity and `measurements_completed=true`; IOSurface CPU-copy,
staging and error counters were zero. The verified correlation report at
`Q/host3115-displaylink/timing-analysis/correlation-analysis.md` contains
8,595 target/callback records: 4,581 (53.30%) have positive `presentedTime`,
4,014 (46.70%) are zero, and none are nil. Target/callback intervals have a
8.333 ms median (about a 120 Hz target), while positive presentations are
about 38.2 callbacks per second under this load with a 25 ms median interval;
the trace records one paired pause/unpause transition per timing record. This
is host diagnostic evidence, not physical refresh, game FPS or final-image
acceptance. Native transport remains opt-in with MMAP as the default.

Host3116 is installed from `Q/host3116-install-receipt.json` as build
`2026103116`, source commit
`3a113d28608daaf5807a18767f5678b3b736cd42`, with deep-strict codesign. Its
focused receipt at `Q/host3116-build/host3116-focused-tests-receipt.json`
records 71 tests passed with zero failures; the successful logs record
`[104/105] Applying MeoMeoPlayer` and `[104/106] Emitting module
EmulatorNativeTests`, and the final build receipt status is passed. Continuous
display-link mode
remains explicitly opt-in and default OFF; the predeclared A/B was not completed (A1 was attempted and excluded after a pre-workload Home ANR), so no A/B result or default promotion is accepted. The A1 run was
excluded before workload comparison because the pre-workload Home UI had an
input-focus ANR; `Q/host3116-ab/A1/excluded-anr.json` records the 5-second
`FocusEvent(hasFocus=true)` timeout and no ANR waiver.

The V19 AOSP runtime was rejected at the DPI-640 Quick Settings gate. The
private Google V19 build terminal succeeded, but its product was not
downloaded, packaged, or adopted; promotion remains blocked. The V19 strict
fix at `586` has 292 Packaging tests and 19 Quick Settings tests passing, with
one skip in each suite. The V20 AOSP build failed in the
precompile/patch-validation stage because the legacy V19 migration metadata
did not bind the recorded V18 predecessor. V21 AOSP-only Azure run
`5e7a8526-04a1-4f84-89ad-674f6d62bc3a` completed with remote result `PASSED`
and no Google bundle. The subsequent local clone-delta package transfer also
passed: `system.json` lists 204 product files (SHA-256
`6d7d20fcdc695e6ea54ea95c25fcf0cf2428e719549e171024406ad91a9c459c`) and the
distribution audit is SHA-256
`7fa9d1329a804cc76744e511bdd3b301221b4dac210fe0e3cc17eb165d2b0e47` and
reports zero Google APKs and accounts.
The composition/f91-derived V21 candidate then passed its native pipeline. The
pipeline result is
`Q/native-v21-candidate-20261031/v21-native-execution-20261031T133437Z/v21-native-pipeline-result.json`
(SHA-256
`f4f5f04eb147d87c1db8e66033b4c2523e13782d7e9b4def52898d68cc9436b5`), and
the resulting `MeoMeoAndroid-V21-AOSP-GPU0046.meomeosystem` manifest is
SHA-256
`caf8f1497199351b616d802b7c6734c937db6d83343bc06aa899dd1953e5bbc0`.
The full-OS plan-only stage passed against the actual Host3113 harness. The
subsequent fresh V21 root acceptance was rejected after 181.019 seconds at
DPI 640 Quick Settings: root UID 0, ANGLE Metal, browser/navigation and the
DPI 120/320 checks passed, the ANR begin/end gate was zero, and owned-runtime
cleanup exited 0, but the 900-second health stage was not reached. The tile
measured 57 dp raw at `[64,464,784,692]`; its parent clipped the bottom at
660, leaving 49 dp visible, and the 72 dp natural-size patch did not resolve
the defect. Recents also settled as two left-stacked cards with envelope
`x=254..772` (center about 513 versus the 800 display center); the detailed
assessment is `Q/native-v21-root-acceptance-20261031/recents-balance-defect-assessment.md`.
V21 promotion remains off/rejected. The latest V21 Quick Settings/font-scale
1.0 DPI 640 acceptance also failed; the Quick Settings fix remains pending.
The Recents diagnostic source candidate at `b403b7f` is source-approved with
14 focused tests and has no runtime validation. V22 Quick Settings and
Recents source work remains in progress; no later runtime result is claimed
here.

The P-bound action intentionally moves guest focus; after refocus, the exact
ASCII probe succeeded. MMAP remains the normal display path; IOSurface,
CAMetalDisplayLink and timing diagnostics remain explicit opt-ins, with no
default transport or pacing promotion. Physical 240 Hz, physical controller,
trackpad pinch and physical IME composition remain unclaimed.

The old-bundle/rbuild cleanup preserved the production Google/user data,
current Host3116 app, latest Host3115 backup, source, logs and receipts. Its
deletion receipt at
`Q/cleanup-receipts/AppBuild-old-bundles-and-rbuild-20261031/deletion.json`
records an immediate observed available-space delta of 859,770,880 bytes;
the larger manifest clone totals are accounting, not a claim of physical
space reclaimed. The latest direct `df -k` reread at
`2026-10-31T15:18:28Z` reports 32,961,108 KiB available on
`/System/Volumes/Data`. No fresh cold-boot gate was run; the
documented fresh 8 GiB userdata gate still requires 9.6 GiB free and remains
unwaived.

The Android V14 guest is built from commit
`24209e1973653ac3df3bf4000a1e31fac1d8318d`. It compiled on the Linux builder,
passed the product resource and signer checks, and was downloaded with all
58 inventory rows verified. Its first strict cold boot was rejected by the
existing ANR gate: `com.android.phone` timed out handling SIM-state delivery
before the root, density, Recents and 900-second health checks. The captured
stack is insufficient to attribute the timeout to ART, Telephony or the
Quickstep change. The failed run remains evidence; the image is not accepted
or installed as the user's replacement.
A second diagnostic cold run passed the Phone ANR gate and the DPI 120, 320
and 640 Recents checks, plus font scale 2.0 at the base density. It was
rejected at DPI 640 combined with font scale 2.0: the Quick Settings header
and footer leave too little clipped viewport height for a usable tile. The
original cold-boot ANR rejection is retained. Neither run accepts V14 for
adoption or establishes its 900-second health gate.

Android V15, frozen at `4519505`, built and packaged with all 202 listed files
reverified. It changes the compact Quick Settings header constraint from text
size to a density-based parent while retaining scaled text and the 48dp touch
floor. A strict cold run reached root, ANGLE Metal, browser, notification, rotation,
normal Recents and density 120/320. It failed Recents at DPI 640 while the
browser remained foreground, so neither the combined DPI 640/font 2.0 case
nor the 900-second health observation was reached. Actual DPI 640 Quick
Settings also shows overlapping foreground-service footer icons and text;
the earlier numeric tile gate does not establish visual quality. V15 remains
unaccepted. The independent next
candidate `2787e42` adds build-time `speed` AOT only for the `TeleService`
module: prior actual artifacts report its compiler filter as `verify`.
V18 builds this optimization; whether it resolves Phone ANRs remains unverified. Read-only Azure output
inspection directly confirmed V15 `SpeedApps=[]` and the TeleService ODEX
header `compiler-filter=verify`, separately from the older V14 guest log.

The next Android image is frozen at `0cf28eb648e19dd073426e03ad4220ae26b75597`.
V16 is a build iteration of Android 16/API 36. Quickstep V8 waits for the
replacement Recents container's actual started lifecycle and preserves the
animation handler through configuration recreation; ordinary destruction
still invalidates it. The QS footer gives its weighted text rows a finite
width and reduces padding only in the short landscape configuration. The
source chain was replayed against exact upstream fixtures, including repeat
compact-QS/corners/footer application. GuestOS ran 346 tests with six skips;
managed packaging ran 277 with one skip. These are source checks, not image
acceptance. V16 did not reach Ninja; the V18 build below incorporates these changes. Rendered DPI/font checks remain pending.

The current bounded checkpoint supersedes those pre-V18 counts for status
reporting: the pre-GPU-gate XCTest run recorded 852 tests with 39 skips and
zero failures. After the bounded GPU-gate fixes, focused follow-ups passed
17/17 with one skip and 28/28 with 13 skips. GuestOS ran 349 tests with six
skips, and Packaging ran 281 tests with one skip. V16 and V17 failed their
pre-Ninja validators; fixes landed in
`c68be72` and `9d28ed9`. V18 guest run `69b8b406`, using the `9d28ed9`
correction, exited its build with code 0 and finished at `08:14:24Z`. The V18 product download verified all 59 rows and left its base unchanged;
the package validated 200 files. Its original native system smoke passed
1111.071 seconds: root UID 0, ANGLE Metal, browser/navigation, all five
density/font cases, 900 health seconds with 180 samples, zero target ANRs,
and clean runtime removal with exit 0. Actual screenshots still reject the
combined DPI 640/font-2 visual result: Home captions truncate and a 72dp QS
tile is clipped to 49dp behind the footer. The old hierarchy gate accepted
that clipped tile because its 48dp touch floor was met. Functional success
does not accept the visual result. Home correction `ada793e` retains readable
columns and a shorter Browser caption; the QS scroll measurement and native
full-content/reveal checks are being corrected for the next build. The
separate IOSurface lifecycle diagnostic completed 900.036 seconds of workload
in 957.126 seconds, received 4,250 frames, recorded zero transport errors and
zero acknowledgement failures, and exited cleanly. It proves the producer to
DisplayBridge path only; it did not instantiate the GUI Metal consumer. The
static AOT speed proof is retained at
`QA/gpu0046-native-acceptance-prep/v18-aot-capture-20261031T082636Z` with
receipt prefix `3e23…`; it is static evidence only. The GPU0046 source gate at
`b54fe3c` was independently reviewed with no actionable issues, but native
transport remains disabled by default.

The installed host checkpoint is now Host3116, build `2026103116`, from
`3a113d28608daaf5807a18767f5678b3b736cd42`. Its install receipt is
`Q/host3116-install-receipt.json`; deep-strict codesign and the source bundle
are recorded there. The focused receipt at
`Q/host3116-build/host3116-focused-tests-receipt.json` records 71 tests passed
with zero failures. Host3115's V18 run and verified timing correlation remain
diagnostic only: 4,581 of 8,595 records (53.30%) had positive
`presentedTime`, 4,014 (46.70%) were zero, and positive presentations were
about 38.2 callbacks per second under load, with one paired pause/unpause
transition per record. No physical refresh or game-FPS result follows.
Continuous display-link mode remains opt-in and default OFF; its predeclared
A/B was not completed (A1 was attempted and excluded after a pre-workload Home ANR), so no A/B result or default promotion is accepted.
Earlier Host3108 macro normal/error/Tab-focus captures and Host3110/3111 input
and native diagnostics remain retained. No physical controller was connected;
physical controller, trackpad pinch and IME acceptance remain open.
The installed host3112 CAMetalDisplayLink diagnostic is rejected after an
orientation-transform clear failure and subsequent SIGSEGV. Host3113's actual
V18 QA boot, hide/Home/four-rotation sequence, and persisted Controls OFF →
Save → open editor → Down selected Tap → Tab → Done result are recorded above.
Host3113's two workloads, Host3114's timing run and Host3115's bounded
120-second run are complete. Host3115's timing correlation is verified in
`Q/host3115-displaylink/timing-analysis/correlation-analysis.md`, but it
remains a host diagnostic and does not promote a display mode or establish
physical refresh.

Build 3103 actual GUI checks confirmed the corrected sensor axis fields,
invalid-range rejection, keyboard focus, profile saving, pointer capture and
Escape release. Macro recording produced three real input events and a saved
JSON document; a 60-second wait could be cancelled from the toolbar. The same
inspection found clipped macro headers after recording. Actual validation-error
captures of both 3104 and 3105 still clipped the headers. Verified 3106
instance captures now retain the full Library/name header, error, footer and
Done action; Tab moves from the name to the source editor. The 3107
recheck additionally exposes the full diagnostic and Error value in the
accessibility tree. VoiceOver and
Full Keyboard Access acceptance remain open. The manager also avoids unchanged
`@Published` writes, with a Combine emission regression. A 60.165-second idle observation of 3104 used 0.5 seconds of process CPU
(0.831% of one core); no controlled before/after reduction is claimed.

A separate live QEMU stack captured `qemu_hvf_cpu_thread_fn → hvf_vcpu_exec →
Hv::Vcpu::run`: host HVF execution is verified for the sampled 3103 session.
The old production guest also exposed a Home focus ANR whose RenderThread
waited in the emulator GL shader/program path. This is separate from the
Phone boot ANR and is not attributed to the new pointer mapping.

| Gap | Implementation and current evidence | Remaining acceptance |
| --- | --- | --- |
| Recent Apps after a DPI/font change | V27-retry3 from `afcb8a1` uses page-normalized predicted task origins, visible-only page ordinals and the original raw grid translations. Its full-OS run passed all five DPI/font cases and 900 health seconds. Actual DPI-120 groups with 2/3/4 tasks center at x=800 with zero center error and no clipped cards. The 317-case managed packaging run had one explicit skip and no failures. | Snapshot pixels remain defective in some cards after configuration changes. A fresh opaque Browser task removes the large split but retains an approximately 8-pixel left strip despite a 1600×900, density-120, nontranslucent snapshot entry. Raw snapshot pixels versus thumbnail-child geometry still need discrimination. Complete post-rotation, high-density and large-font visual acceptance remains open; a centered group alone does not accept its thumbnails. Earlier rejected image results remain in WorkQueue and Q. |
| Physical controller mappings | Typed buttons/sticks, radial deadzone math and a GameController adapter route through the existing control planner and contact ownership. Focus admission starts closed, terminal transitions release controls, and callbacks received while unfocused are ignored. Connected controllers are observed without an implicit Bluetooth discovery scan. | Packaged host and native editor inspected; saved-profile persistence and radial sensitivity are covered by focused tests. Actual disconnect/focus cleanup, guest delivery, and a physical controller test remain. Mapped touches do not establish Android HID or haptics support. |
| Motion sensors | Acceleration and gyroscope commands use authenticated getSensor/setSensor RPCs. Shake reads and restores the previous value. Tests cover service errors, finite limits and cancellation. A native sheet is implemented. | Host 3102 live RPC read/set/shake/restore passed with 512 guest SensorManager samples per sensor. Shake restored the actual pre-pulse value, and final reads restored session baselines. Native normal, invalid-range and keyboard states were captured again on 3103; the corrected axis fields expose editable text-field roles without duplicate visible labels. |
| Locked relative aiming | Pure delta/geometry policy, app-local cursor capture and the display planner integration are implemented. Escape, focus and teardown release paths are explicit. AppKit relative delta signs preserve the upper-left guest coordinate convention. | Packaged 3103 capture and Escape release were observed in the native Device menu. In 3105, the Android probe received paired down/up at (799.951, 449.973) for a configured (800, 450) anchor during capture; ordinary uncaptured input retained its cursor-based position. Build 3108 adds a per-button capture epoch ledger: late releases are suppressed and a fresh uncaptured down clears stale state. A stateful sequence test passed; physical delta direction, held-motion release and reconnect remain. Capture always requires an explicit user action. |
| Trackpad and wheel | AppKit scroll phases, sensitivity/direction and the logical scroll bridge already exist. Earlier bounded input QA observed wheel delivery. | 3104 actual Android callbacks confirmed wheel ACTION_SCROLL, key down/up and touch down/up; the saved macro reloaded in a fresh process and produced guest touches at its saved normalized coordinates. Physical trackpad feel, momentum and focus/rotation round trips remain. |
| CPU display copies | The normal path still copies MMAP pixels into owned memory, then into Metal staging storage. The V18 IOSurface lifecycle diagnostic completed 900.036 workload seconds with 4,250 frames, zero transport/ack failures and zero producer CPU readback bytes. Host3115's actual V18 QA run completed with zero IOSurface CPU-copy bytes, zero staging bytes and zero error counters; its verified correlation was 53.30% positive `presentedTime` and 46.70% zero under load. Host3116 remains opt-in with MMAP default. | The lifecycle run proves producer-to-DisplayBridge; the Host3115 run and correlation report remain bounded host diagnostics, not long acceptance, physical refresh or game-FPS evidence. Host3113's two 120-second asynchronous GPU workloads, Host3114's opt-in timing run and Host3115's 120-second run are retained with their diagnostic judgments. The earlier corrected cold run's Phone ANR remains historical negative evidence. The rejected owned-frame no-copy experiment remains off. |
| Live resize and orientation | Host chrome/content geometry and guest resolution are separate. Normal resizing preserves guest resolution; orientation transforms and per-orientation window sizes are implemented. | Continuous resize/input-to-present measurements on the accepted image and exact host. One scripted resize does not establish perceived smoothness. |
| Macros and profiles | Existing mapped touch/key events share bridge observation with recording. Profile import/export, finite repeats and interval playback exist. | 3103 actual profile save and macro record/save/play/cancel paths were exercised; fresh-process reload and guest touch effects passed in 3104. 3106 repaired the observed clipping; 3107 repeated normal/error/keyboard captures and exposed the diagnostic in the accessibility tree. Raw controller HID, sensor DSL commands, scheduling and haptics are not claimed. |
| IME/text and multipoint input | The retained controls report identifies a distinct input-method branch (tag 8), keyboard delivery and multipoint tags 14–16; this is static MuMu symbol evidence. Host3110 verified plain ASCII and exact Vietnamese/combining/Han/emoji paste, plus six real guest two-pointer MOVE samples for the corrected keyboard-bound pinch. The P-bound action intentionally moves guest focus; refocus then passed the exact ASCII probe. Host3113's native Controls OFF → Save → editor → Done probe preserved `keyMappingEnabled=false`. | Physical trackpad pinch remains unexercised. Physical controller and physical IME composition remain unclaimed; the Host3113 probe used native UI controls only. |
| Magnify/rotate gesture adapters | The retained controls report exposes smartMagnify, magnify, rotate and native resize hooks; these names establish compiled capability only. Host3110's corrected keyboard-bound pinch produced six real guest MOVE samples over 180 ms and clean pointer-up/up. | Physical pinch/rotate, momentum and input round-trip acceptance remain open. No runtime parity claim is made. |
| Keymap/control schema and editor | Static MuMu evidence separates input-manager, keymap-manager, handler and slot/joystick models; the report recommends typed control families and editor overlays. | MeoMeo mapped touch/key recording and profile import/export are exercised, but complete typed control-family coverage, editor semantics and guest delivery remain unaccepted. No physical controller was connected for this run. |
| Display-linked pacing and FPS policy | Static MuMu evidence exposes CVDisplayLink and pacing/FPS symbols; embedded configuration values are not proof of an effective live session. Host3110 captured `layerDisplaySyncEnabled=true`, three drawables, `presentsWithTransaction=false`, `preferredFramesPerSecond=60` and screen maximum 120. Host3113's actual V18 QA boot captured the display link enabled with a 120 FPS preference and 120 FPS screen maximum. Host3115 includes the `f341ac0` timing correlation coverage and the verified 8,595-record correlation. Host3116's focused receipt records 71 tests passed. | Host3115's 120-second run had 53.30% positive and 46.70% zero `presentedTime` records, with target/callback timing up to about 120 Hz and positive presentations about 38.2/sec under load; the trace records one pause/unpause pair per record. These startup/configuration and timing observations do not establish performance, scanout or physical 240 FPS. The predeclared Host3116 A/B was not completed (A1 was attempted and excluded after a pre-workload Home ANR); MMAP remains default and native timing/pacing remains opt-in, with no default pacing change or promotion accepted. |
| Camera path | The retained graphics report identifies a CPU-accessible MacCamera path and explicitly separates it from guest display. | No MeoMeo camera feature or transport acceptance was assessed in this map; camera parity remains unclaimed. |

The three retained MuMu reports do not assess guest device identity, IMEI or
IMSI, so this record makes no closure claim for that area. Root remains bounded
by the existing package/runtime evidence and the separate certification,
Integrity, DRM and publisher boundaries; the added static rows do not broaden
that claim. Static MuMu symbols remain shipped-code evidence, not observed
runtime behavior.

## Implementation boundaries

The input implementation is independent MeoMeo source. The MuMu inspection
informed behavior and ownership decisions; proprietary binaries, decompiled
code and private inspection artifacts are excluded from the source release.

The guest remains ARM64 with Host GPU and ANGLE Metal. A guest kernel message
that nested KVM is unavailable does not identify the host CPU accelerator;
Apple HVF must be verified from the host engine configuration and runtime.
No software renderer is an acceptance substitute. Native IOSurface would remove CPU readback and
host pixel upload from the display loop while retaining one producer GPU
blit. It is not a claim of zero copies through the entire graphics stack.

Physical presentation, received frames, submitted Metal commands and guest
draw callbacks are different measurements. A 240 Hz request or a callback
rate does not establish physical 240 FPS, game FPS or parity with MuMu.

Google Play Store launch, root consent, device certification, Play Integrity,
DRM and a publisher's admission check are separate outcomes. Google-bearing
images stay on the owner's machine and private builder; only the Google-free
AOSP distribution is eligible for the authorized private GitHub release.

## Source map

- [Architecture and evidence boundaries](MuMu-Architecture-Review.md)
- [Prior integration checkpoint](MuMu-Inspired-Update-20261030.md)
- [Host UI contract](macOS-27-UI-Guidelines.md)
- [Display and measurements](DisplayPerformance.md)
- [Controls planner](../Sources/EmulatorCore/ControlPlanner.swift)
- [Motion sensor contract](../Sources/EmulatorCore/MotionSensor.swift)
- [Guest readiness patch](../GuestOS/navigation/quickstep-config-preload-readiness.patch)

The original inspection reports are retained under the local QA collection
`MuMu-REA-20261026`: `REPORT.md`, `meomeo-comparison.md`,
`graphics/findings.md`, and `controls/final-findings.md`.

The V18 runtime `pm art dump com.android.phone` observation separately reports
`arm64: [status=speed] [reason=prebuilt]` at the expected TeleService ODEX.
This confirms actual AOT selection for that session; one successful cold boot
does not guarantee future boots. Committed-text recovery fix `a04eadd` has
five focused tests passing, but is not yet in the installed 3108 app.

### 31 October: native lifecycle and remaining rendered gap

The V18 native IOSurface diagnostic completed its 900-second workload with
4,250 received frames, no transport errors or acknowledgement failures, and
clean owned runtime exit. It verifies the producer-to-DisplayBridge path only.
A subsequent separate host3108 GUI session observed native texture import and
Metal presentation with `actualUploadMode=iosurface`, zero CPU pixel-copy /
upload bytes and zero staging bytes. The paired 120-second asynchronous GUI
samples measured guest onDraw callback rates of 221.975 and 208.275 Hz, while
actual Metal presentation was approximately 59.5 presented FPS and 57
unique-content FPS at a roughly 16.6667 ms interval. These are separate
boundaries and do not
establish MuMu parity or physical 240 FPS. Host3110 also verified six real
guest two-pointer MOVE samples over the corrected 180 ms keyboard-pinch path,
plain ASCII, and exact Unicode paste. The P-bound action intentionally moves
guest focus; refocus then passed the exact ASCII probe. Host3111's native-19
held-lease workload passed as a diagnostic only. Host3113 then completed two
bounded workloads, Host3114 completed the opt-in timing run, and Host3115
completed a bounded 120-second run with measurements complete. The verified
Host3115 correlation reports 4,581 positive and 4,014 zero `presentedTime`
records out of 8,595, with positive presentations about 38.2/sec under load;
it remains diagnostic evidence. Two independent GUI launches on the final
image remain a separate proof requirement.

V18's original system smoke passed functionally, but its actual DPI640/font2
Home and QS captures remain visually rejected. The V19 source/build and
59-row AOSP clone and package completed, but the V19 runtime was rejected at
the DPI-640 Quick Settings gate. The private Google V19 build terminal
succeeded, but its product was not downloaded, packaged, or adopted, so
promotion remains blocked. The V19 strict fix at `586` has 292 Packaging tests
and 19 Quick Settings tests passing, with one skip in each suite. The V19
candidate corrects measured caption budgets and pager intrinsic-height
reporting, preserving system density/font scale and the fixed QS footer. Its
stronger hierarchy gate rejects the captured clipped tile and limits any
scroll reveal to one genuine viewport-only recovery with fresh frame/bounds
evidence.

The V20 AOSP build failed in the precompile/patch-validation stage because the
legacy V19 migration metadata did not bind the recorded V18 predecessor. V21
AOSP-only run `5e7a8526-04a1-4f84-89ad-674f6d62bc3a` completed its Azure
terminal with remote result `PASSED`; the subsequent local clone-delta
package passed with a 204-file `system.json` manifest (SHA-256
`6d7d20fcdc695e6ea54ea95c25fcf0cf2428e719549e171024406ad91a9c459c`) and no
Google bundle. The composition/f91-derived candidate passed its native
pipeline (result SHA-256
`f4f5f04eb147d87c1db8e66033b4c2523e13782d7e9b4def52898d68cc9436b5`), and its
GPU0046 candidate manifest is SHA-256
`caf8f1497199351b616d802b7c6734c937db6d83343bc06aa899dd1953e5bbc0`.
The full-OS plan-only stage passed against the actual Host3113 harness, but
fresh runtime acceptance was then rejected after 181.019 seconds at DPI 640
Quick Settings; the Recents capture also showed two left-stacked cards rather
than a centered layout. See
`Q/native-v21-root-acceptance-20261031/recents-balance-defect-assessment.md`.
V21 promotion remains off/rejected. The latest V21 Quick Settings/font-scale
1.0 DPI 640 acceptance also failed, and the Quick Settings fix remains
pending. Recents source candidate `b403b7f` is source-approved with 14
focused tests and no runtime validation; V22 Quick Settings/Recents source
work remains in progress. The installed
host3112 opt-in CAMetalDisplayLink diagnostic is rejected after an actual
`CAMetalLayerInvalidOperation` during orientation-transform clear and a
subsequent SIGSEGV. Host3113 commit `2a88518` is built and installed; its
actual V18 QA boot, hide/Home/four-rotation sequence and persisted Controls OFF
→ Save → editor → Done probe passed. Host3113's two 120-second workloads and
Host3114's opt-in timing diagnostic completed with performance judgment left
unevaluated. Physical 240 Hz, physical controller/trackpad pinch, and physical
IME composition remain unclaimed.
