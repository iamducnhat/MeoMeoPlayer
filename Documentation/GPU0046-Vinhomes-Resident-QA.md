# GPU0046: Vinhomes Resident graphics-stall investigation

Status: corrected backend and host installed; bounded runtime checks passed
on 30 October 2026. The scope is the reproduced graphics stall and the checks
below, including the normal manager-launched session.

## Reproduced failure

On 29 October 2026, the installed GPU0045 system reproduced the reported
Vinhomes Resident freeze. The unmodified Android package was
`com.vinhomes.resident`, version 1.6.0 (184), targeting API 36. It used Flutter
Impeller OpenGLES. The selected hardware path was Host GPU, gfxstream GLES,
and ANGLE Metal on Apple M3 Pro; no software renderer was selected.

The Resident process and ADB remained alive, but the application stayed on its
splash screen. SurfaceFlinger reported a driver stall. Both a bounded Android
screenshot request and a bounded SurfaceFlinger query timed out. The crash
buffer was empty. This was a graphics-pipeline stall, rather than an observed
termination of the Resident process.

A separate explicit QA launch used native IOSurface transport, with no
continuous screenshot-polling cycles. Resident stalled there as well. This
rules out continuous MMAP screenshot polling as a necessary trigger for this
failure. It does not establish native IOSurface acceptance or change the
installed package's `native_iosurface_verified=false` capability.

## Direct debugger evidence

A bounded LLDB attach stopped at a libc++ hardening assertion:

```text
vector.h:414: __n < size() failed: vector[] index out of bounds
translator::gles2::glInvalidateFramebuffer + 684
```

The translator built an attachment vector, then passed
`&emulatedAttachments[0]` to the driver. A zero attachment count leaves that
vector empty. Indexing element zero violates the vector bounds contract even
though the GLES operation permits an empty attachment list.

The trapped render thread still held the context-structure read lock. Other
render threads and context creation then waited behind it; Flutter's raster
thread waited for render-control synchronization. The lock queues were an
effect of the assertion in this reproduction. This evidence does not justify
removing the GPU0045 lock/lifetime protection or replacing ANGLE Metal.

## Implementation boundary

GPU0046 is a host GLES translator correction. It must retain the GPU0045
context/lifetime changes, hardware backend, guest images, user data and input
contract. It must neither modify the Resident APK nor disable Impeller.

The native change is reproduced from exact source preimages and built as a
single GLES2 translation-unit replacement. GPU0045 backend and support
archives are reused unchanged; the build receipt must identify this reuse
rather than claim those objects were rebuilt for GPU0046. Package derivation
and host acceptance must bind the resulting backend and layered provenance.

## Built and installed candidate

The first build was rejected before installation: its overlay had been derived
from clean upstream and removed prepared native-default-framebuffer branches.
The rejected source and receipt are retained in the local QA evidence. The
corrected candidate uses the complete prepared preimage and preserves both
existing branches.

| Identity | SHA-256 |
| --- | --- |
| Prepared `gles_v30_imp.cpp` preimage | `c2a6619d203606f0b7467ed36b69b1f1afb247d95009406dd85993b114e9fca4` |
| Corrected source postimage | `8eb64f72fa36f3ee03593b8d2b22fb7020f5d05136cd92fc84c5fb5b7537614c` |
| Corrected patch | `b21b6ea1e6e975844f3d455f46ceceb52484d69b2b802ee2d368b5b595fefb76` |
| Installed backend dylib | `f91fcd87e6ead575e37c4685c9cd247de95ca70cc0a8d7545824815ba4eb29bd` |
| Installed GPU0046 system manifest | `374873484031ec88440d481418b4707419ff86c315af5dee1183131e425bbfd4` |

The release ID is `gpu0046-empty-invalidation-20261029`. Exactly one archive
member, `gles_v2_imp.cpp.o`, was rebuilt; that translation unit includes
`gles_v30_imp.cpp`. The eight other GLES2 archive members and the frozen
GPU0045 backend/support archives were reused unchanged. The receipt states
this incremental scope explicitly.

The managed installer retained the previous GPU0045 package for rollback and
reported `device_userdata: untouched`. The Android engine executable, guest
image inventory and ADB hashes remained unchanged. Native IOSurface promotion
remains false; the normal display transport is still MMAP.

## Source, build and initial runtime checks

- Three native source regression tests pass. The executable test extracts the
  actual helper and both patched entry points, then compiles/runs them with
  small GLES/context/dispatcher shims. It checks invalid target precedence,
  negative and zero counts, negative sub-framebuffer dimensions with zero
  count, positive attachment translation and positive dispatch.
- The Android GLES3 pbuffer probe passed 16 API cases on ANGLE Metal / Apple
  M3 Pro. Two optional `EXT_discard_framebuffer` cases were skipped because
  that extension was not advertised. The API returns do not prove that every
  Java wrapper call reached a particular host instruction; the extracted
  native test separately covers the host functions.
- Vinhomes Resident rendered its notification prompt, welcome screen and next
  onboarding screen. Back dismissed the notification prompt without granting
  notification access. An Android screenshot returned successfully and
  SurfaceFlinger queries remained responsive.
- A cold launch exceeded the Android `am start -W` display-wait deadline, then
  rendered the welcome screen. This result is retained as a launch-latency
  limitation, rather than counted as an immediate successful launch.
- Host click and drag produced real guest touch receipts. Host scrolling
  produced `ACTION_SCROLL` with nonzero vertical axis. Eleven touch devices
  were present. Typing `Settings` on the Mac keyboard updated Android's app
  search. These input checks used the explicit mixed-input QA selector while
  the new package's external capability receipt was being revalidated.

## Sustained and normal-session acceptance

The sustained run lasted **1,200.44 seconds**, from 00:08:58 through 00:28:58
on 30 October 2026. It kept the existing Mac workload running. All 41 health
samples found the same live engine; Resident remained present. Four planned
Home/force-stop/cold-launch cycles exercised context teardown and recreation.
The four `am start -W` records reported cold-launch times of 1,404, 1,250,
2,153 and 1,336 ms. All eleven bounded screenshots returned valid PNGs in
0.183–0.271 seconds. The captured stream contained no new Resident crash/ANR,
driver-stall or vector-bounds hardening messages.

That soak used normal MMAP presentation and the explicit mixed-input QA
selector while its new package-bound input receipt was being revalidated.
After it passed, a create-only external evidence/review pair was published
for this exact manifest, engine, host provenance and image inventory. The
manager and instance were then relaunched normally, with the receipt resolving
`explicit_mixed_input_v1`. No IOSurface promotion was added.

The final normal session passed:

- Root shell returned `uid=0(root)`; Play Store rendered in that same boot.
- Host click and wheel generated real guest touch and `ACTION_SCROLL`
  receipts after the restart.
- The toolbar and native rotation shortcut exercised all four actual Android
  orientations. PNG dimensions alternated between 900 × 1,600 and
  1,600 × 900; the original landscape orientation was restored.
- Resident rendered welcome, onboarding details and the empty login form.
  Host clicks and fenced ADB input were used in this pre-login navigation;
  no authenticated Resident workflow was exercised.
- SurfaceFlinger still answered and the Resident process remained alive.
- The same base APK and three split APK installation paths were present;
  neither Resident nor its userdata was replaced or cleared.
- Both owned diagnostic APKs were removed. The regular instance was left
  running for the user.

The final manager executable SHA-256 is
`53472d8766c903fa5aaf3c09beaf1019254808fb4a685044bfa46a43ed4e6e0d`.
The manager and per-instance executable share Mach-O UUID
`C0D5A4F8-0E50-3926-B5F0-68C8719637E8`. Their whole-file hashes differ because
the child is signed for its separate instance bundle identity; the child's
signature was verified rather than treating that expected hash difference as
a stale executable.

The native regression suite passed 3 tests; package derivation passed 4 Python
tests. Five focused Swift GPU0046 tests passed with the real staged packages
and no skips, including rejection of forged parent status, guest provenance
and fingerprint after generic inventory refresh. The macOS 27 static policy
check passed for 30 host Swift files. These static checks do not establish
visual/accessibility acceptance of unrelated host surfaces.

## Remaining limits

Two post-boot `am start -W` calls exceeded its display-wait deadline (10,839
and 10,552 ms), then yielded responsive rendered UI after the notification
prompt was dismissed. Those are retained as timeout observations; no
input-to-first-present timing was measured, so they are not evidence of a
finished cold-start optimization. The four later soak launches completed as
reported above.

Acceptance ends at Resident's login form. Authenticated screens, every other
application and long-term universal stability have not been established by
this run. MMAP pixel copying remains; zero-copy/IOSurface promotion and 240 FPS
are separate work.

Local evidence is kept under the developer QA directory
`QA/resident-freeze-20261029/`. Raw logs, screenshots, account data, APKs,
compiled engines and Google-containing images are not repository payloads.

The generated unified patch retains its exact context bytes and pinned hash.
A whole-diff whitespace check flags context-only blank lines in that artifact;
all other staged files pass the whitespace check. Forward/reverse patch
application and the source postimage hash are checked by the native harness.
