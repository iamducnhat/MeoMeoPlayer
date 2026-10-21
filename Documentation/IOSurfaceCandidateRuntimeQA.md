# IOSurface `new0017` candidate runtime QA

This document describes the isolated QA path for the private `new0017`
gfxstream candidate prepared on 21 October 2026. It is an execution
procedure, not a production rollout approval.

## Candidate identity

The staged package is:

```text
~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261021/iosurface-transport/private-iosurface-fence-poll-lock-scope-new0017.meomeosystem
```

Its release ID is
`meomeo-android-iosurface-new0017-candidate-20261021`. The package binds:

| Item | SHA-256 |
| --- | --- |
| candidate `system.json` | `1861dfa0edf5a1acbe1fe24e761c85a3c236c7c8c3c1ca9a8b116f396217601c` |
| candidate `emulator/lib64/libgfxstream_backend.dylib` | `c1383347a9ef33d987b7e5544d35d94332151d061e654fb9285b1ec89d294c60` |
| candidate host provenance | `63b6cb230edb16bf0f66866d677202543c105f2b57bd6008ec74170c6f8f04f5` |
| candidate delta receipt | `87d2da01a576fc27ad440582ad5d04acb000037093d511a58aa4cd568b97bb65` |

The candidate backend is an arm64 Mach-O dylib with a valid existing ad-hoc
linker signature. The packager does not resign it because resigning would
change the bound candidate digest.

The canonical installed package remains separate:

```text
~/Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem
```

The canonical verification values observed while staging the candidate were:

```text
system.json                                  284b6958ebfc9ef1b9701cfec641395b0865026626e79d2645c6def4a52a5cec
emulator/lib64/libgfxstream_backend.dylib    5b330f0b17bdcc0b1043f3d5ada5ad3975fd13198603be212d7f1927acb8a8bc
provenance/host/managed-host-provenance.json 65ad870242b12aa6f82cec5dc51737923d4af65933d29bc603feffd231ddded3
```

Do not replace, install, or edit that package for candidate QA.

## Required safety state

The D53 instance must be stopped before the clone run. The validator checks
this by scanning the process list and fails closed if a process refers to the
source instance. The current instance must be allowed to shut down normally;
do not kill it just to start this procedure. The source instance directory is:

```text
~/Library/Application Support/MeoMeoPlayer/Runtime/instances/D53B5E9D-2953-4C9F-AAB0-2B74824B9E73
```

The run output must be a new, empty path outside `Documents`, for example:

```sh
RUN_ROOT="$HOME/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261021/iosurface-transport/qa-new0017-$(date +%Y%m%d-%H%M%S)"
```

For `--preflight-only`, `--output` is a report file rather than a run
directory; use a separate path such as
`PREFLIGHT_REPORT=.../preflight-new0017-<timestamp>.json`. Never reuse a failed
run directory or a preflight report path. The validator intentionally requires
create-only output paths.

## Candidate launch command

Before a booting run, prepare these operator-owned inputs:

```sh
BASE_SYSTEM="$HOME/Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem"
CANDIDATE_SYSTEM="$HOME/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261021/iosurface-transport/private-iosurface-fence-poll-lock-scope-new0017.meomeosystem"
D53_INSTANCE="$HOME/Library/Application Support/MeoMeoPlayer/Runtime/instances/D53B5E9D-2953-4C9F-AAB0-2B74824B9E73"
GMS_BUNDLE="/absolute/path/to/validated-gms-bundle"
FRESH_BOOT_PROOF="/absolute/path/to/passed-candidate-native-lifecycle-proof.json"
BASELINE_RUNTIME="/absolute/path/to/d53-runtime-app-baseline.json"
APKSIGNER="/absolute/path/to/apksigner"
PLATFORM_CERT_SHA256="<64-lowercase-hex-platform-certificate-digest>"
RUN_ROOT="$HOME/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261021/iosurface-transport/qa-new0017-$(date +%Y%m%d-%H%M%S)"
PREFLIGHT_REPORT="$HOME/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261021/iosurface-transport/preflight-new0017-$(date +%Y%m%d-%H%M%S).json"
```

Run the validator with the candidate package in both `--candidate-system` and
`--host-system`:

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

The two package arguments have different roles. `--candidate-system` is the
exact artifact whose guest tree is staged and whose manifest is bound into the
fresh-boot proof. `--host-system` is the protected package cloned as the host
runtime. Supplying the candidate for both is the validator's explicit combined
host+guest path; it is what makes the cloned QEMU load the candidate
`libgfxstream_backend.dylib`. Supplying the canonical package as
`--host-system` would run the old backend and would not test `new0017`.

The helper performs an APFS copy-on-write clone of the candidate package and
the stopped D53 instance. It stages candidate guest files into the package
clone, deliberately skips candidate `userdata.img`, rebases only clone-owned
qcow2 headers when necessary, and launches the clone with `-gpu host`. It never
writes the canonical package or the source instance. It uses private console,
gRPC, and ADB-server ports and removes the run-owned processes before writing
`validation-report.json`.

`MEOMEOPLAYER_IOSURFACE=1` is intentionally explicit for this candidate. The
candidate host provenance changes the inherited production IOSurface layer to
`production_rollout_accepted=false`; the normal app path therefore remains
fail-closed. The validator copies its parent environment into the QEMU child,
and the managed runtime turns this override into a fresh per-launch
`MEOMEOPLAYER_IOSURFACE_SERVICE` namespace. The graphics argument remains
`-gpu host`; there is no software-rendering fallback in this path.

## Fresh-boot prerequisite

`--fresh-boot-proof` must be an independently captured, passed candidate
runtime proof. Do not create a JSON file by hand. It must bind the exact
candidate package path and manifest digest, show the Host GPU/ANGLE/Metal
renderer, nonzero frame progress, root and Play Store continuity, clean exit,
and canonical immutability. A native lifecycle proof must cover at least the
validator's 900-second workload. A short boot screenshot, a package file hash,
or the candidate build receipt is not a fresh-boot proof.

The runtime baseline must be captured from live D53 before shutdown and must
contain the exact active APK paths, version codes, hashes, platform
certificates, and v3 verification for Play Store, GMS, and GSF. The candidate
package's prebaked GMS digest is checked separately. The GMS bundle and
platform certificate digest are operator inputs and must come from their
existing validated receipts.

The existing QEMU-focused `Scripts/full-guest-shutdown-regression.py` receipt
must not be relabeled as proof for this backend: that helper owns a separate
QEMU derivation path. The fresh proof for this package must name this exact
candidate and run with the explicit IOSurface override, or be produced by the
native lifecycle harness after it is given this candidate package as its
managed-system input.

If a required proof is not available, run only the non-boot preflight first:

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

The preflight validates package family, source identity, image digests, root
protocol, GMS continuity, candidate host/guest binding, and source paths. It
does not boot Android, test Play Store, prove root at runtime, or prove GPU
frames.

## Acceptance boundary

This candidate is deliberately `candidate_only_not_installed`:

* `new0017` is an external incremental gfxstream build that recompiles and
  links the changed translation unit against the existing native graph.
* The receipt records `full_release_build=false`, `runtime_launch=false`, and
  `install=false`; it also records no software or CPU fallback.
* The candidate package is not production-accepted and must not be adopted by
  the normal instance launcher merely because `system-verify` succeeds.

Before a production swap, the same source revision must have a reproducible
full Darwin arm64 release graph, a fresh candidate lifecycle/Host GPU proof,
pixel and frame-progress evidence, root/Play continuity, clean shutdown and
restart evidence, and a longer soak. Only then may the existing stopped-instance
backup and guarded managed-system adoption path be used. This document does
not authorize that swap.

## Reproducibility gaps carried by the previous engine receipt

The `new0016` receipt is useful provenance, but it does not establish a
reproducible full engine release. Its recorded build was `clean=false` and an
incremental Ninja invocation for only `gfxstream_backend_static` and
`lib64/libgfxstream_backend.dylib`, with ten candidate translation units. The
receipt also records `installed_or_launched=false`, `runtime_launch=false`, and
`install=false`. The source freeze and the 27-file composed freeze identify
inputs; they do not replace a complete dependency graph, toolchain lock, and
all-output release receipt.

The receipt names Xcode 26.6 with the macOS 26.5 SDK, while this repository's
host product targets macOS 27.0. There is no evidence in that receipt of a
clean rebuild under the macOS 27 SDK, a complete `darwin-aarch64` emulator
release graph, re-signed/verified transitive host outputs, or a package-level
reproduction from source. It also has no runtime pixel gate, long Host GPU
soak, root/Play continuity proof, or clean restart evidence for the new
backend. `new0017` deliberately preserves these limitations and is therefore
staged as a candidate only.
