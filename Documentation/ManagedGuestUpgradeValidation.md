# Managed guest upgrade clone validation

`Scripts/validate-managed-guest-upgrade-clone.py` is a bounded, source-protected
clone validation path for a guest package update. It does not install a managed
system, change `AndroidRuntime.prepare`, alter the distribution guard, or
choose a candidate automatically. The candidate package must be supplied as
an explicit path, so a builder receipt can name the final artifact when it is
available.

The command has two modes. `--preflight-only` validates package inventories and
provenance without creating a clone. A booting run requires a passed fresh-boot
receipt from the existing full-guest/GPU validation owner, then clones the
protected host package and the complete offline instance with `cp -cR` on
APFS. It copies the candidate guest tree into the host clone while skipping
the candidate `system-images/android-36/meomeo/arm64-v8a/userdata.img`. The
cloned AVD's data, cache, encryption key, and snapshots therefore originate
from the offline D53 clone. It uses private console, gRPC, and ADB-server
ports, and writes only below the new `--output` run directory.

Keep `--instance` bound to the canonical stopped D53 directory. A separately
created APFS backup remains an adoption or transaction receipt owned by the
caller; it is not substituted for `--instance` and the helper never writes to
it. With `--hash-large-state`, compare the backup's path-independent
`tree_identity(...)["entries_sha256"]` with
`source_receipts_before.instance.tree.entries_sha256` in the validation
report. The digest covers every relative path, kind, size, allocated-block
count, and full file content; the absolute root path is recorded separately.
The helper recomputes the same source tree receipt after clone cleanup and
stores it before the userdata and backing-chain checks, so a later failure
still leaves the before/after full-tree evidence available for review.

An invocation should bind the exact builder artifact and all protected inputs:

```sh
python3 Scripts/validate-managed-guest-upgrade-clone.py \
  --base-system "$OLD_MANAGED_SYSTEM" \
  --candidate-system "$FINAL_CANDIDATE_MANAGED_SYSTEM" \
  --host-system "$PROTECTED_CANONICAL_HOST_SYSTEM" \
  --instance "$D53_INSTANCE" \
  --output "$RUN_ROOT" \
  --gms-bundle "$GMS_BUNDLE" \
  --fresh-boot-proof "$FRESH_CANDIDATE_BOOT_RECEIPT" \
  --baseline-runtime-evidence "$D53_RUNTIME_BASELINE" \
  --qemu-img "$(command -v qemu-img)" \
  --apksigner "$APKSIGNER" \
  --platform-cert-sha256 "$PLATFORM_CERT_SHA256" \
  --hash-large-state \
  --console-port 5664 --grpc-port 8664 --adb-server-port 5064
```

`--hash-large-state` is mandatory for every booting clone. It makes the
source and clone receipts content-complete, including sparse disk files; the
metadata-only mode remains available only for `--preflight-only`.

The external fresh-guest receipt must use exactly one of the two schemas
accepted by the validator. They are alternate proof producers with separate
required shapes; a partial report from either producer is rejected.

* `meomeoplayer.host-gpu-validation.v1` is the full-guest report emitted by
  `Scripts/full-guest-shutdown-regression.py` through the shared HardwareSoak
  reporter. The validator does not infer success from a top-level `status`
  field. It requires an empty `errors` list, `guest_assertions.boot_completed`,
  `soak.completed=true`, `duration_requested_seconds >= 900`,
  `soak.target_seconds >= 900`, `soak.elapsed_seconds >= 900` and at least the
  requested and target durations, positive `soak.frames` and
  `soak.nonzero_rgb_frames`, matching positive frame counters, and zero RPC
  errors. It also requires `shutdown.clean_exit_zero=true` with
  `shutdown.engine_exit_code=0`, plus the full helper cleanup receipt:
  non-empty `cleanup.completed_at`, `cleanup.engine_exit_code=0`,
  `cleanup.canonical_mutated=false`, and `cleanup.owned_avd_mutated=false`.
  The candidate manifest/path, `managed_package.installed=false`, and
  canonical manifest/QEMU immutability checks remain mandatory.
* `meomeoplayer.managed-android-long-lifecycle.v1` is the final native Swift
  `AndroidRuntime`/`DisplayBridge` lifecycle report. It must be
  `status=passed`, `stage=complete`, error-free, bound to the exact candidate
  package and its manifest, engine, ADB, image and inventory fingerprints, and
  have equal `canonical_before`/`canonical_after` snapshots. Its claims must
  confirm boot fencing, UID 0, frame progress, ANGLE/Metal hardware rendering,
  no software renderer, zero runtime exit status, and clean netsim/runtime
  cleanup. The Home/Settings offline workload and its frame-arrival progress
  must each satisfy the native 900-second minimum, and post-stop diagnostics
  must contain no new engine or runtime artifacts.

For both schemas, a boot-only, interrupted, stale, candidate-mismatched, or
canonical-mutating report fails closed. The native report may also be paired
with the optional raw full-guest companion receipt; the CLI accepts that
companion only when the primary fresh-boot proof uses the native schema.

The offline gate proves the package family (`product`, product ID, variant,
ABI, and API level), matching Android source tag/manifest/goldfish commits,
matching kernel and ramdisk digests, a protected host package containing the
selected base guest, the exact operator-provided prebaked GMS input, and the
managed `meomeorootd`/`su` route. It validates every package inventory and
guest image digest against the package's own bound provenance. The root
protocol receipt records the local protocol source version and hashes; it is a
source contract and does not claim that a binary was built from those files.
Vendor digests are recorded and the staged clone is checked against the
candidate vendor image; vendor equality with the base is not required for this
candidate policy.

The boot gate records `sys.boot_completed`, UID 0 ADB identity, root-broker
status, `getenforce`, root-daemon context, HOME resolution and package path,
Root UI package path, Store and GMS package paths, and APK signer digests.
Home and Root UI must match the supplied platform signer digest. For the
three Google packages, the clone gate requires
`--baseline-runtime-evidence`, a
`meomeoplayer.runtime-app-baseline.v1` JSON capture made from the live D53
before it is stopped. The capture binds the original boot ID and serial, each
package's version code, every active APK path and SHA-256, the base APK's
active certificate SHA-256, and `base_v3_verified: true`. The clone must have
the same package paths, version codes, APK bytes, base certificate, and v3
verification result. A missing entry, new path, changed hash, changed signer,
or changed version fails closed; the harness never accepts an arbitrary newer
Google APK. The candidate's prebaked GMS bundle digest is still checked
separately in the offline gate, so runtime continuity does not weaken the
candidate-image provenance check. The run never enables or grants the managed
root broker; `adb root` only restarts adbd inside the cloned data partition.

The baseline capture is an external prerequisite and must be produced while
the real D53 is booted, before the full guest is shut down. Its minimum shape
is:

```json
{
  "schema": "meomeoplayer.runtime-app-baseline.v1",
  "boot_id": "<D53 /proc/sys/kernel/random/boot_id>",
  "serial": "<ADB serial>",
  "packages": {
    "com.google.android.gms": {
      "version_code": "<dumpsys package versionCode>",
      "paths": ["/data/app/.../base.apk"],
      "apk_sha256": {"/data/app/.../base.apk": "<sha256>"},
      "base_certificate_sha256": "<apksigner certificate digest>",
      "base_v3_verified": true
    }
  }
}
```

The capture must include `com.android.vending`, `com.google.android.gms`, and
`com.google.android.gsf`; split APK paths, when present, must also be listed
and hashed. The helper validates the file itself and records its SHA-256 in
`validation-report.json`, making the runtime result bound to the exact
offline capture. `--preflight-only` may validate package inputs without this
file because it does not boot a guest; every booting clone run requires it.

The prepared external capture helper is
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/capture-primary-gms-baseline.py`.
It requires an explicit private ADB port, serial, and output JSON path. For
example, after confirming the live D53 endpoint and before shutting it down:

```sh
python3 /Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/capture-primary-gms-baseline.py \
  --adb "$PRIVATE_ADB" \
  --apksigner "$APKSIGNER" \
  --port 5040 \
  --serial emulator-5554 \
  --out "$E/primary-gms-baseline.json"
```

The helper uses only read-only ADB operations against that explicit endpoint,
fences the boot ID and serial before and after the package capture, pulls the
active APK paths into a host-side evidence directory, and verifies the guest
and pulled SHA-256 values plus v3 signatures and certificate digests. It never
launches a VM, starts or restarts an ADB server, changes guest state, or writes
to guest userdata. It has not been run against the primary guest as part of
preparation; the resulting JSON must be reviewed before the later clone run.

Before cloning, the harness requires the source instance to be stopped and
reads `qemu-img info --backing-chain --output=json` for every
`userdata*.qcow2` in the D53 AVD, and separately checks any `cache*.qcow2`
and `encryption*.qcow2` chains. Each chain member must be a regular image
with the matching family prefix in that AVD and must declare a supported
format (`qcow2` or `raw`). A relative backing such as D53's qcow2-to-qcow2
`userdata-qemu.img.qcow2` → `userdata-qemu.img` chain is retained as-is. If a
stopped source has an absolute backing path inside its own AVD, the harness
rebases only the APFS clone's qcow2 header with
`qemu-img rebase -u -b <clone-backing> -F <format>` (or the installed
qemu-img's advertised long spelling) to the corresponding cloned backing
path; it never rebases or writes the source.
External or unexpected chains fail closed. The report records source,
clone-before, clone-after, rebase operations, and full hashes of the source
userdata, cache, and encryption chain files before and after the run. The
legacy `source_userdata_receipt_before.files` field is the exact flattened
set named by both `source_backing_chain_before` and
`source_auxiliary_backing_chain_before`, so native adoption can compare the
sets without trusting a glob. Each row carries the file hash, chain image,
chain position, format, and normalized backing binding. The report also keeps
`primary_files`/`auxiliary_files` and the separate
`source_userdata_only_receipt_before` field for the historical primary
userdata-only view.

The fresh-boot prerequisite is schema-dispatched. The full-guest shape uses
the `meomeoplayer.host-gpu-validation.v1` gates above, while the native shape
uses the complete `meomeoplayer.managed-android-long-lifecycle.v1` gates above;
the validator does not silently reinterpret one as the other. In either path,
the proof must bind to the exact candidate supplied on the command line and
must prove that the canonical package remained unchanged.

The report distinguishes what this gate can establish from what it cannot:

* It proves a reversible clone boot with the named candidate guest and a D53
  state copy, candidate userdata is not copied, sources remain unchanged, and
  the run-owned processes are cleaned up.
* It does not prove Play account sign-in, network service acceptance, Play
  Integrity, production cutover, cryptographic authenticity of source hashes,
  or that the source root protocol files are linked to guest binaries.
* It does not authorize adoption. An operator must review the report and make
  any eventual production migration through the existing guarded runtime path.

Every booting run writes `validation-report.json` only after cleanup. A failed
run remains a disposable run directory; inspect its report and logs, then
remove that run directory after review. The base package, candidate package,
protected host package, and D53 instance are never deleted, replaced, or
rewritten by this helper.
