# IOSurface `new0018r1` candidate runtime QA

This document is the bounded QA procedure for the external Host-GPU
IOSurface candidate stack. It records what has been built, what still needs a
fresh guest run, and the evidence required before any managed system is
installed. It is not a production rollout approval.

## Current status

There are two separate evidence tracks. The immutable build receipt describes
what was compiled in the external candidate tree. A later GUI QA run exercised
a separate `new0018r1` fixture. The GUI observations do not rewrite the
build-time receipt and do not count as the formal fresh native proof.

### Immutable build receipt (build-time only)

The candidate stack is applied in a private copy of the gfxstream source while
the shared checkout, canonical package, VM instances, and normal rendering
path remain unchanged:

| Item | Verified state |
| --- | --- |
| Patch stack | `new0017` fence-poll lock scope → `new0018` producer lifetime → `new0018r1` quarantine attach gate |
| Build receipt status | `built_candidate_external_incremental` |
| Scope status | `candidate_only_not_installed` |
| Architecture | arm64 |
| Full release graph | `false` |
| Install | `false` |
| Runtime launch recorded by this receipt | `false` |
| Software or CPU rendering fallback | `false` |
| Formal runtime/long-soak proof | **Pending** |

These values come from the [new0018r1 build receipt](../NativeRuntime/AndroidEngine/patches/new0018r1-iosurface-quarantine-attach-gate-build-receipt-v2.json).
The receipt is the authoritative status for this candidate; the receipt's
candidate output directory is intentionally not reproduced in this document.

The candidate translation unit compiled for arm64 and the external backend
linked and passed strict code-signature verification. The final candidate
backend digest is recorded in the receipt as
`37b22e3e5770e60faa1b98d8ba8d49e23e0d527d9472afb1a68de646367acd3c`.
The applied candidate source post-image is
`d2f220cb277f99f6992b592474c39fcc05cc1ccfeee3215de3a7a216db3b9bd1`.
Those facts establish a build artifact. They do not, by themselves, establish
a booted Android runtime, a stable visible frame stream, or a successful
shutdown.

The reviewed patch identities bound into the receipt are:

| Patch | SHA-256 |
| --- | --- |
| `new0017-iosurface-fence-poll-lock-scope.patch` | `f681ba4852276ef95c724aebf98f9da195a73e708a0b560468fc7ef98e698909` |
| `new0018-iosurface-producer-lifetime.patch` | `befffe42d9a71169ac7ea8171a497f93e668891955eb50b3b48c5ae27d2a7a82` |
| `new0018r1-iosurface-quarantine-attach-gate.patch` | `1de6e805c6c54a7cabfead6952e24f166fb37cba68954e7afd011ed807ddbedf` |

The patch and its review record are [new0018r1 provenance](../NativeRuntime/AndroidEngine/patches/new0018r1-iosurface-quarantine-attach-gate.provenance.json).
The stack is intentionally candidate-only: the provenance records
`prepared_not_applied`, `installed=false`, `runtime_launched=false`, and no
VM modification. Those are immutable build-receipt fields; they describe this
candidate build and must not be read as a claim that the separate GUI QA never
launched a runtime.

### Separate `new0018r1` GUI QA observation

A separate `new0018r1` GUI fixture did launch with Host GPU and native
IOSurface. The bounded observation reached at least **40,800 published
frames**, with **0 fence failures**, **0 fence timeouts**,
`cpu_readback_bytes=0`, and **0 Metal errors**. One early unstable context
restore diagnostic (`12297`) was observed, but frame publication continued
after it. These counters are useful runtime evidence; they are not a claim of
240 FPS, visible scanout, or formal candidate acceptance.

The eight-case Home check was partial. UIAutomator case `c09` timed out at 10
seconds, and a later bounded ADB probe ended with `serial not found` after
0.145 seconds. Neither observation proves an Android or GPU deadlock. The QA
controller sent a graceful authenticated gRPC `SHUTDOWN`, accepted at
`16:50:15 UTC`; process PID `67572` was gone by `16:51`. An exact durable
process exit code was not captured, so clean exit remains unproven for the
formal gate.

The final guest Linux source run beginning `1c7b…` completed **246/246** in
about **2:48**. Its download hash was still in progress and it had not been
booted; that source-build result is separate from the GUI observation and is
not runtime acceptance evidence. The formal fresh native 900-second proof is
still pending.

## What `new0018r1` changes

The final delta protects the attach point after the producer-lifetime changes
in `new0018`. Under the transport mutex it rechecks the process quarantine
gate immediately before newly allocated IOSurface/pbuffer storage is
published to a slot. If the gate is set, the replacement remains caller-owned
and is destroyed only after leaving the mutex. Existing slot storage,
quarantined storage, and fences whose GPU lifetime is unproven are left alone.

`new0018` supplies the underlying producer ownership rule: a slot remains
producer-owned throughout submit; resize, ABANDON, expiry, peer death, new
requests, and teardown cannot recycle it while that operation is in flight.
An unverified EGL result is fail-closed: the fence and matching storage are
quarantined, new requests and allocations are rejected, and unsafe context or
surface destruction is skipped until process cleanup. The display path stays
GPU-resident and does not add CPU pixel readback or a software renderer. See
the [new0018 provenance](../NativeRuntime/AndroidEngine/patches/new0018-iosurface-producer-lifetime.provenance.json)
for the ownership and failure-path record.

The stack remains bounded by the existing three-slot producer ring. A
quarantined slot is retained rather than recycled, and the process-level gate
prevents repeated reinitialisation from allocating an unbounded retired pool.
This is a fail-stop safety boundary; it is not a recovery claim.

The known shutdown limitation remains deliberate: an `EGL_FOREVER` wait, or a
driver call that never returns, can still block transport teardown. The
candidate does not replace that wait with a timeout, destroy an unverified
fence, or switch to software rendering. A runtime test must record this as a
bounded failure if it occurs.

## Build the external candidate

Run this from the repository root after the Android Engine checkout and its
pinned toolchain have been prepared:

```sh
./Scripts/build-android-engine.sh \
  --iosurface-quarantine-candidate \
  --jobs 2
```

The [build helper](../Scripts/build-android-engine.sh) accepts this action and
passes the three reviewed patch/provenance pairs to
`build-iosurface-candidate.py`. It performs an external incremental build and
does not install, launch, mutate the shared source/build tree, or enable a
software fallback. The helper's `--jobs` range is 1–4; `2` is the reproducible
bounded setting used by the checked receipt.

Before using a newly generated receipt for packaging, check that its status is
`built_candidate_external_incremental`, its scope is
`candidate_only_not_installed`, and its build fields still report
`full_release_build=false`, `install=false`, `runtime_launch=false`, and
`software_rendering_fallback=false`.

## Derive a patch-stack managed-system package

Packaging is a separate create-only step. The derivation helper accepts the
actual receipt, staged backend, and protected base package; it does not accept
an arbitrary patch-list flag and it never installs or starts a VM. Set each
path to an operator-owned absolute path outside the repository's tracked
source tree:

```sh
BASE_SYSTEM="${BASE_SYSTEM:?set the protected base .meomeosystem path}"
STAGED_BACKEND="${STAGED_BACKEND:?set the final staged arm64 libgfxstream_backend.dylib path}"
CANDIDATE_RECEIPT="${CANDIDATE_RECEIPT:?set the new0018r1 build receipt path}"
PATCH_STACK_OUTPUT="${PATCH_STACK_OUTPUT:?set a new absolute output path outside Documents}"
CANDIDATE_BACKEND_SHA256="${CANDIDATE_BACKEND_SHA256:?set the 64-hex staged backend digest}"

python3 Scripts/derive-iosurface-candidate-system.py \
  --base-system "$BASE_SYSTEM" \
  --staged-backend "$STAGED_BACKEND" \
  --candidate-receipt "$CANDIDATE_RECEIPT" \
  --output "$PATCH_STACK_OUTPUT" \
  --release-id "meomeo-android-iosurface-new0018r1-patch-stack-candidate" \
  --candidate-prefix "new0018r1-iosurface-quarantine-attach-gate-candidate" \
  --candidate-package-schema \
    meomeoplayer.android-engine.iosurface-patch-stack-candidate-package.v1 \
  --expected-backend-sha256 "$CANDIDATE_BACKEND_SHA256"
```

The helper verifies the approved three-patch stack, the source post-image, the
receipt schema, and the staged backend digest. Its output is a new candidate
package only. Keep the base package and every canonical instance untouched.

## Fresh runtime QA inputs

The runtime validator must operate on a stopped disposable clone. It must not
be pointed at an active or canonical instance. Use placeholders below rather
than copying private package, VM, certificate, or Google-bundle paths into
this document:

```sh
BASE_SYSTEM="/absolute/path/to/protected/base-system.meomeosystem"
CANDIDATE_SYSTEM="/absolute/path/to/new0018r1-candidate.meomeosystem"
D53_INSTANCE="/absolute/path/to/stopped-source-instance"
GMS_BUNDLE="/absolute/path/to/validated-gms-bundle"
FRESH_BOOT_PROOF="/absolute/path/to/independent-fresh-boot-proof.json"
BASELINE_RUNTIME="/absolute/path/to/live-runtime-baseline.json"
APKSIGNER="/absolute/path/to/apksigner"
PLATFORM_CERT_SHA256="<64-lowercase-hex-platform-certificate-digest>"
RUN_ROOT="/absolute/path/to/new-empty-output/qa-new0018r1-<timestamp>"
PREFLIGHT_REPORT="/absolute/path/to/new-output/preflight-new0018r1-<timestamp>.json"
```

The candidate package is supplied as both candidate and host system so the
cloned managed runtime loads the candidate Host-GPU backend. The source
instance must be stopped normally before the validator is invoked. Use fresh,
unused ports owned by the run:

```sh
MEOMEOPLAYER_IOSURFACE=1 \
python3 Scripts/validate-managed-guest-upgrade-clone.py \
  --base-system "$BASE_SYSTEM" \
  --candidate-system "$CANDIDATE_SYSTEM" \
  --host-system "$CANDIDATE_SYSTEM" \
  --instance "$D53_INSTANCE" \
  --output "$RUN_ROOT" \
  --gms-bundle "$GMS_BUNDLE" \
  --fresh-boot-proof "$FRESH_BOOT_PROOF" \
  --baseline-runtime-evidence "$BASELINE_RUNTIME" \
  --qemu-img "$(command -v qemu-img)" \
  --apksigner "$APKSIGNER" \
  --platform-cert-sha256 "$PLATFORM_CERT_SHA256" \
  --hash-large-state \
  --console-port 5664 \
  --grpc-port 8664 \
  --adb-server-port 5064
```

`MEOMEOPLAYER_IOSURFACE=1` is the explicit candidate QA override. The
graphics argument remains `-gpu host`; there is no software-rendering
fallback. The validator creates an APFS clone, stages candidate guest files,
uses run-owned ports, and removes run-owned processes before writing its
report. It does not authorize promotion.

If the independent fresh-boot proof is not ready, run only the offline
preflight. The preflight checks package family, source identity, image
digests, root protocol, Google-services continuity, candidate binding, and
source paths; it does not boot Android, prove root, prove Play Store, or prove
GPU frames:

```sh
python3 Scripts/validate-managed-guest-upgrade-clone.py \
  --preflight-only \
  --base-system "$BASE_SYSTEM" \
  --candidate-system "$CANDIDATE_SYSTEM" \
  --host-system "$CANDIDATE_SYSTEM" \
  --instance "$D53_INSTANCE" \
  --output "$PREFLIGHT_REPORT" \
  --gms-bundle "$GMS_BUNDLE" \
  --platform-cert-sha256 "$PLATFORM_CERT_SHA256"
```

## Evidence gates

Do not mark the candidate accepted until a new runtime report binds the exact
candidate package and shows all of the following:

1. Android boots from a fresh disposable clone with `-gpu host` and the
   ANGLE/Metal Host-GPU renderer selected.
2. The native IOSurface transport publishes progressing frames without CPU
   pixel readback, software fallback, fence-lifetime failures, or an unsafe
   slot recycle.
3. The guest remains functional through Home, navigation, notifications,
   Quick Settings, application launch, root consent, Play Store, GMS/GSF, and
   Liên Quân package continuity where those checks are part of the run.
4. Resize, visibility changes, reconnect, ABANDON/ACK, and clean shutdown do
   not reuse a producer-owned surface or destroy an unverified fence.
5. The run exits cleanly, can be started again, and leaves the protected base
   package and source instance unchanged.
6. A bounded foreground/visibility-aware soak records frame arrival,
   presentation, fence, lease, and memory counters separately. A draw-entry
   rate, callback rate, or synthetic workload rate must not be reported as
   game FPS, panel refresh, physical scanout, or a 240 FPS guarantee.

The [display-performance record](DisplayPerformance.md) defines the visibility
and presentation measurement boundary. In particular, a callback or receive
counter is not proof that a frame reached a visible drawable, and diagnostic
readback must remain outside native transport timing.

## Predecessor `new0017` soak evidence

The bounded predecessor run supplied for this QA sequence covered **620.47 s
(about ten minutes)**, issued **207 ADB commands**, recorded **0 ADB command
timeouts**, and recorded **0 CPU-readback fence failures**. Visibility was
variable during that run. Therefore it is useful as a stability predecessor,
but it is not a controlled continuously visible-window measurement and does
not establish 240 FPS, 240 Hz scanout, or game FPS.

Those numbers describe the predecessor run only; they are not a runtime result
for `new0018` or `new0018r1`. The repository's
[display-performance record](DisplayPerformance.md) documents the required
visibility/presentation distinctions and the limits on interpreting earlier
soaks. The raw private run artifact is not duplicated here.

## Acceptance boundary and known limits

The immutable `new0018r1` build receipt remains the build-time stopping point:

* the arm64 external candidate was built and linked;
* the three patch identities and source post-image are bound by the receipt
  and [new0018r1 provenance](../NativeRuntime/AndroidEngine/patches/new0018r1-iosurface-quarantine-attach-gate.provenance.json);
* the shared source/build/install trees were not modified;
* the receipt still records `installed=false` and `runtime_launch=false`;
* those receipt fields are build-time metadata and are separate from the
  `new0018r1` GUI QA fixture that did launch;
* the full Darwin arm64 release graph, fresh disposable boot, frame/pixel
  gate, root/Play continuity, reconnect/resize, clean restart, and formal
  900-second Host-GPU soak remain pending.

The GUI QA observation is therefore recorded as a bounded diagnostic result,
not as a passed candidate receipt: frame publication continued after the
`12297` context-restore diagnostic, but the Home/UIAutomator checks were
partial and the exact process exit code was not durably captured. The formal
native proof must still produce the schema-bound 900-second report described
above before any managed-system adoption decision.

The attach gate is defensive and bounded. If the producer cannot prove fence
completion or slot identity, it stops the transport and retains the affected
fence/storage rather than risking reuse. Up to the existing three-slot ring
may remain quarantined until process cleanup. The `EGL_FOREVER` shutdown wait
limitation remains; a driver hang can still prevent teardown. Neither case is
resolved by switching to software rendering.

Promotion requires a separate reviewed acceptance receipt and an explicit
managed-system adoption step. A successful preflight, package hash, source
compile, or candidate dylib signature alone is insufficient.
