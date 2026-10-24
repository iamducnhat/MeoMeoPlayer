# Android Emulator host engine

This directory documents the source bootstrap for MeoMeoPlayer's Android
host engine. The executable source and build output live outside the
repository so a large partial AOSP checkout does not pollute the app source:

- source checkout: ~/Library/Developer/MeoMeoPlayer/AndroidEngine/source
- release artifacts: ~/Library/Developer/MeoMeoPlayer/AndroidEngine/artifacts
- provenance and status: ~/Library/Developer/MeoMeoPlayer/AndroidEngine/provenance
- sync/build logs: ~/Library/Logs/MeoMeoPlayer/AndroidEngine
- repo launcher/source cache: ~/Library/Caches/MeoMeoPlayer/AndroidEngineSource

Run Scripts/build-android-engine.sh --help for the bounded workflow. The
default action fetches and parses the official emu-main-dev manifest, creates
a local repo launcher, performs a Darwin-filtered depth-1 partial checkout,
and invokes the upstream release build for darwin_aarch64 with two jobs by
default. An explicit `--jobs` can select up to four. The script stops before
sync or build if free disk space would be below
60 GiB.

The build entrypoint is the upstream external/qemu/android/rebuild.sh. It uses
the official CMake toolchain and produces an
sdk-repo-darwin_aarch64-emulator-*.zip distribution. The script records the
manifest revision, external QEMU revision, repo-launcher digest, artifact
digest, host architecture, Rosetta check, and exact log path in JSON
provenance files.

The wrapper explicitly selects `QTWEBENGINE:BOOL=FALSE` and
`OPTION_MINBUILD:BOOL=TRUE` through upstream's `--cmake_option` arguments.
The native macOS app owns its UI. The upstream engine still requires Qt host
tools and non-WebEngine Qt libraries to compile; `-no-window` selects its
headless runtime path. The build retains existing output between attempts.

This source bootstrap is only the host-engine layer. It does not create a
guest system image, bundle Google Play or GMS, provide a device certificate,
change Play Integrity outcomes, or claim support for reading another process'
memory. Those are separate guest, policy, and debugging boundaries and must be
validated with an actual built artifact before being described as supported.

The source is obtained from the official Android Open Source Project manifest
and platform/external/qemu; no proprietary MuMuPlayer or BlueStacks code is
copied or inferred into this tree.

## Local host compatibility patches

The build wrapper applies the checked-in patches under `patches/` with
`git apply --check` and records their hashes and application state in source
provenance. They currently allow the installed macOS SDK 26.5 in upstream's
explicit SDK list, make the prebuilts distribution directory reusable after
a failed configure, and let release builds exclude upstream unit-test targets
from the default build. They also carry the bounded netsim callback-lifetime
fix recorded in `NativeRuntime/QEMU/Patches/`: its gRPC and QEMU source
baselines are pinned, it refuses an unknown baseline, and it is idempotent
when already applied. The follow-up `0006-netsim-callback-holds.patch` is
applied only after the null-factory patch has been verified as its
predecessor; it cannot silently replace or reorder that earlier repair. Its
affected-file and baseline list is loaded from its checked-in provenance
record and cross-checked against every patch diff path, so the build wrapper
does not assume a fixed number of QEMU files. If the follow-up is already
applied, the wrapper verifies its reverse image first and treats the verified
post-image as proof that the predecessor is present; it does not try to
reverse or mutate the shared checkout. These patches do not modify Android
device identity or attestation.

The callback patch touches two repo projects, so the wrapper applies
`0004-grpc-callback-null-function.patch` in `external/grpc`, then applies
`0005-netsim-callback-null-factory.patch` and its pinned follow-up
`0006-netsim-callback-holds.patch` in `external/qemu`. When reusing a build
directory with a Ninja dependency database, it runs a separate read-only
`ninja -t deps` query for each affected header: `callback_common.h` and
`SimpleAsyncGrpc.h`. It discovers every target that includes the selected
header, resolves those targets through compiler `.d`/`.daux` files or the
build target path, then removes each stale object and dependency file before
Ninja runs. If a reported target cannot be resolved, the wrapper stops instead
of claiming complete coverage. A depfile-only fallback is used only for a
tree without `.ninja_deps`. Each invalidation marker fingerprints
`.ninja_deps` and the build archives, so a changed dependency database or
archive cannot be hidden by a patch/source-only marker; after a successful
build the fingerprints are refreshed. This avoids relying on a short
hand-maintained list of generated translation units and prevents a stale
header-dependent object from remaining in a static archive. The final binary
review contract for the selected linker owner is documented in
`NativeRuntime/QEMU/Patches/provenance.json`.

Patch selection is explicit. The QEMU host layer applies only the canonical
`0001`, `0002`, and `0003-optional-upstream-unit-targets.patch` files, then
the pinned callback patches; gfxstream uses only its three named integration
patches. Other `.patch` files in the directory, including the noncanonical
`0003-optional-upstream-unit-targets 2.patch` duplicate and experimental
`new0007`/`new0008` diagnostics, are reported as unmanaged and are never
auto-applied. Source provenance records the canonical managed patch set and
the unmanaged file diagnostics separately.

`new0017-iosurface-fence-poll-lock-scope.patch` is a reviewed, candidate-only
gfxstream change. It is deliberately excluded from the normal `--build-only`
and `--all` paths because its preimage is the current composed-v3 working-tree
source rather than a clean Git commit. To build a bounded external candidate,
run:

```sh
Scripts/build-android-engine.sh --iosurface-candidate --jobs 2
```

The action checks the patch/provenance SHA-256 values, gfxstream commit, and
the exact `host/meomeo_iosurface_capture.cpp` preimage before copying that one
translation unit into an external candidate overlay. It runs `ninja -t
commands` read-only, recompiles the changed translation unit with the existing
arm64 compiler command, replaces only that member in a copied gfxstream static
archive, and links a candidate dylib with the existing native link command.
The candidate and its build receipt live below
`~/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/`; the shared source,
existing Ninja objects/archives, installed distribution, and running player are
not modified or launched. The command does not enable a software-rendering
fallback. This is an incremental compile/link proof, not a full release build
or runtime/long-soak GPU result; those remain separate gates.

`new0042-iosurface-request-current.patch` is a separate, candidate-only
request-current extension. Its exact file inventory, preimage/postimage hashes,
and limits are recorded in the adjacent
`new0042-iosurface-request-current.provenance.json`. The normal engine build
does not apply it. To inspect an external gfxstream checkout without changing
it, run:

```sh
python3 Scripts/apply-gpu0042-request-current.py \
  --source-root /absolute/path/to/AndroidEngine/source
```

The helper accepts only the pinned gfxstream commit and the recorded regular
file inventory. It runs in read-only mode by default. Applying the patch
requires the explicit `--apply` flag and an exact preimage; an already applied
postimage is checked with Git's reverse patch check. It does not create a
candidate build, copy an engine, install an image, or start a VM.

The bounded GPU0042 candidate driver is a separate explicit step. Start with
the read-only plan, which applies the ten-file patch to a temporary sparse
overlay, computes the fourteen-member dependency closure, checks the source,
depfile, object, and complete dependency hashes for the nine unaffected
members, and measures available space:

```sh
python3 Scripts/build-gpu0042-candidate.py --jobs 2
```

Only after reviewing that plan may a caller request the external candidate
build:

```sh
python3 Scripts/build-gpu0042-candidate.py --build --jobs 2
```

The driver mirrors every affected translation unit into the overlay so quoted
includes cannot silently fall through to the shared checkout. If reuse cannot
be proven for all nine unaffected members, it rebuilds all twenty-three before
archiving them and relinking the backend; unrelated runtime libraries are
only hashed and reused. The default output is
`AndroidEngine/candidates/new0042-iosurface-request-current-20261025/` and is
candidate-only: the script never installs it, starts a VM, uses ADB, changes
the normal engine builder, or enables software rendering. A create-only JSON
receipt records the patch inventory, dependency decision, object/archive
membership, link inputs, and the unrun runtime gates.

The v3 transport keeps the existing normal request path intact while allowing
one current-frame request to proceed when one normal request is blocked in a
Mach receive. Current requests serialize with one another, and normal
requests receive one bounded 125 ms retry lease when current demand is
continuous. Once a normal request has been rejected, subsequent current
requests yield while that lease is active, so the retry cannot be consumed by
the current stream. The lease uses the caller's monotonic `steady_clock` tick,
is owned by the authenticated session/euid/PID/pidversion tuple, and is
released when that owner is admitted, explicitly cleaned up, or observed dead.
Repeated normal failures never extend an active or expired lease; after 125 ms
a paused or canceled normal client cannot block current repaint indefinitely.
In the capture worker, an authenticated current request may preempt a normal
demand that is still pending and reply `NO_FRAME` to that superseded normal identity;
an already leased or in-flight render operation is not canceled. A current
request can preempt at most one normal reservation. The current request then
reposts the existing renderer `ColorBuffer` through the native IOSurface path.
It does not take a screenshot, read pixels through the CPU, or switch to
software rendering. Capability negotiation and unknown extension
opcodes fail in a bounded way, and ABANDON retains the exact session/request
identity until the producer accepts cleanup. The capture worker submits the
repost as fire-and-forget work: the non-threaded path has a dedicated one-slot
current queue, while the threaded path uses a bounded try-send with no
result-channel wait. A full or stopped queue completes that exact reservation
with `NO_FRAME`; it does not hold the capture worker while waiting for
RenderWindow. The service is registered only after the lifetime-gated
dispatcher is attached, preventing a startup capability response with zero
features from being cached as permanent unsupported state. ACK and ABANDON
also match the reserved euid, PID, pidversion, and complete Mach audit token,
not only the numeric request pair; dead-peer revalidation repeats that full
peer comparison before reclaiming a slot. Shutdown uses a finite EGL fence
wait. A fence that remains unsignaled is transferred with the complete slot
ring, IOSurface pbuffers, worker EGL context/surface, and borrowed display
handle to an explicit process-lifetime quarantine owner; it is never
recycled speculatively. Teardown marks the service closed and removes its
bootstrap publication before stopping the worker, then destroys the receive
right only after bounded worker cleanup and clears the RenderWindow
dispatcher last. A stale capability probe therefore gets
`SERVICE_UNAVAILABLE`, rather than a cached zero-feature response.

This candidate contract covers the host GLES path only. A post-boundary
IOSurface receipt is evidence that the host received a fresh native surface;
it does not establish atomic SurfaceFlinger/WMS orientation transaction
coherence, Vulkan support, a frame-rate target, or runtime stability. The
patch has source and focused transport/translation-unit checks only; full
engine, VM, ADB, and long-soak validation remain unrun.

`NO_FRAME` and a bounded `TIMEOUT` are producer/request outcomes and are kept
distinct from extension `UNSUPPORTED`. A timeout does not prove that the peer
lacks the extension, and the client does not convert it into an unsupported
capability result.

The invalidation logic has a bounded fixture test that does not fetch source,
modify the Android Engine checkout, or build the emulator:

```sh
Scripts/build-android-engine.sh --self-test
```

It verifies discovery and removal for both callback headers, complete coverage
recording, preservation of the unrelated header's consumer, the `0005` to
`0006` apply sequence, and the no-op behavior when the same dependency
database and archive set are seen again. When a synced QEMU checkout is
available, the patch test uses a temporary detached worktree and removes it
afterward; it never mutates the shared checkout. This is a build-graph and
patch-order test; it does not claim that the native callback fix has passed a
full host build or a long runtime soak.

The host GPU chain is a separate `hardware/google/gfxstream` Git project. The
wrapper applies `new0004-explicit-angle-libraries.patch` and
`new0005-egl-on-egl-es-profile.patch`, and the ABI-safe
`new0006-colorbuffer-lifetime.patch` with `-p4`, all pinned to gfxstream commit
`04d0287b04f72d908c621a919fa2ea5c563b1a66`. It verifies every target blob and
each patch SHA (including `new0006` SHA
`b0a799ae187f93666c8e44c6e537f6cb2b76c0034dfcd33abfbfd3d438be785b`) before
applying, and accepts an already-applied state only when
the reverse check succeeds. Once a managed gfxstream source or header patch is
applied, the normal Ninja dependency graph rebuilds every consumer; the
wrapper keeps no handwritten two-translation-unit shortcut for the GPU path.

Select the installed Xcode containing SDK 26.5 per process:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  Scripts/build-android-engine.sh --build-only --jobs 2
```

This leaves the machine's selected developer directory unchanged. The wrapper
generates a pinned manifest even for `--build-only` and checks that the release
archive came from the current build and contains `emulator/emulator`.

After a successful release build, `Scripts/prepare-android-engine.py` verifies
the archive and source provenance, extracts a new host directory and creates an
engine receipt. The opt-in `AndroidEngineSmokeTests` consumes that receipt to
boot a fresh test guest, require actual UID 0 and a native MMAP frame, and test
memory reads plus native touch against the project's own probe. The test uses
an official debug guest image for bring-up; it does not produce the custom
Android guest or establish game/store/integrity support.

## Recovering the partial host-tool checkout

If repo sync reports "Cannot initialize work tree", or leaves an empty checkout
for common, Darwin clang, the studio JDK, Qt or source archives, the partial
clone may have the tree objects but not the selected blobs. Use
`python3 Scripts/repair-android-engine-checkout.py --dry-run` to inspect the
revisions and missing-object counts. Run the script without `--dry-run` to
repair those checkouts; repeated `--project` arguments can select a subset.
It fetches at most 32 (or explicitly 64) blob object
IDs per HTTP/1.1 request, requires 60 GiB free space, checks for active repo or
git processes and lock files before each batch, and then writes a managed
non-cone sparse-checkout. It derives the clang directory from
external/qemu/android/build/toolchains.json, excludes linux* and windows*
path components from common, and keeps only JDK mac and mac-arm64 paths. Qt
includes Apple Silicon libraries without WebEngine plus the full-layout host
tools and their libraries. These four projects are selected by default. The
optional `--project archive` retains the complete pinned archive tree for legacy
prebuilt rebuilds; the CMake host-engine build does not consume it. The
script writes a JSON provenance report and refuses to overwrite a non-empty or
unowned worktree.

When the external host build is already running, use the one-shot
`Scripts/finish-android-engine-bringup.py --build-log <exact-log-path>`
coordinator after the final Swift and RuntimeBridge source changes are settled.
It captures the status job and protected workspace hashes, including the
RuntimeBridge Python and generated protocol modules, waits up to 12 hours by default for
that same log to reach a fresh `built` state, then creates a new host
destination and receipt, runs the canonical `AndroidEngineSmokeTests` with a
unique report path, and invokes the shared `MeoMeoRuntime android-verify`
gate. At coordinator start it requires the already-built
`.build/debug/MeoMeoRuntime`, copies it into the private `bringup/<UUID>` run
directory, and records and verifies its SHA-256. The copy is reserved for
post-failure cleanup, so a later workspace-drift guard cannot make cleanup
depend on a changed source checkout. The default 600-mode acceptance path
contains the same flat
`meomeoplayer.android-engine-smoke.v1` report consumed by the Swift verifier;
the richer coordinator result is kept at `bringup/<UUID>/bringup-result.json`.
It publishes the acceptance record only once and copies the fresh smoke report
to `output/native/android-engine-smoke.json`; an existing receipt or acceptance
record stops the run rather than being overwritten.
`--dry-run` checks the captured job, workspace, and existing cleanup executable
hash without starting children,
and `--self-test` exercises workspace-drift, job-mismatch, stale/skipped
report, and create-only-file checks without claiming a real boot. The
coordinator never enables an app preference, restarts the user's VM, resets a
default SDK/ADB, or makes game, Play Store, or Play Integrity claims.
Use `--runtime-cli /absolute/path/to/MeoMeoRuntime` when the verified Swift
product was built with an external SwiftPM scratch directory. Use
`--swift-build-dir /absolute/path/to/SwiftProductBuild` to append that
directory as `--scratch-path` to the canonical Swift smoke command. The CLI
must already be an executable regular file; the scratch path must be an
absolute directory outside Apple SDK directories. A real coordinator run
creates that scratch root if it is absent, while `--dry-run` requires it to
already exist. When either option is omitted, the coordinator retains its
repository `.build` executable and SwiftPM default scratch behavior.
Only after the acceptance record is created does it attempt the minimal
timestamped update to the existing development-verification and runtime-scope
JSON facts; a metadata-update warning never removes the acceptance record. If
the smoke process fails, is interrupted, or times out, the coordinator first
terminates its owned process group and then invokes the hash-verified private
copy's `android-cleanup <smoke-report>` command. Missing, partial, or
already-cleaned guest reports are recorded separately and never create an
acceptance record. Ctrl-C and coordinator `SIGTERM` use this same bounded
termination and cleanup path.

For a release-oriented host build, the optional
`0003-optional-upstream-unit-targets.patch` adds
`MEOMEOPLAYER_BUILD_UPSTREAM_TESTS`, defaulting to `ON` so the upstream graph
keeps its existing behavior. Set it to `FALSE` with
`--cmake_option MEOMEOPLAYER_BUILD_UPSTREAM_TESTS:BOOL=FALSE` to keep the test
targets available for explicit builds while excluding their executables from
the default `all` target. This only reduces upstream test compilation; it does
not remove test definitions, CTest registration, runtime targets, or license
metadata. `BUILD_TESTING:BOOL=FALSE` and `OPTION_ASTC_TESTS:BOOL=FALSE` remain
separate, narrower third-party test controls.
