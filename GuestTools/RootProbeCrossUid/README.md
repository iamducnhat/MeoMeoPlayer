# MeoMeo RootProbe cross-UID acceptance artifact

This directory contains a **QA-only** memory acceptance fixture made from two
ordinary Android applications:

* `dev.meomeoplayer.rootprobecanary` is the target. It runs a signature-gated,
  exported Binder service in a named target process, allocates one fresh
  32-byte `SecureRandom` marker in a private read-only native page, and returns
  only bounded metadata plus the marker SHA-256.
* `dev.meomeoplayer.rootprobe.crossuid` is the requester. It has a separate
  package and therefore a separate Android application UID. It generates the
  run token internally, opens one Binder session, verifies the target PID/UID,
  package, process, session and marker identity, and sends one fixed command
  through the normal app-facing `/system/bin/su` route.

The two APKs are signed by the same disposable QA key so the target's custom
`signature` permission can protect the Binder boundary without collapsing the
two packages into a shared UID. The service also checks the exact requester
package, UID and Binder peer PID on every session operation. A target-generated
session token and requester-generated run token must remain unchanged for the
whole read.

The command is compiled into `CrossUidCanaryCommand` and is constructed only
from authenticated Binder metadata and the requester's own PID:

```text
printf 'MEOMEO_CROSS_UID_V1 run=<internal-token> session=<target-token> requester_pid=<own-pid> target_pid=<bound-pid>\n'; id -u; dd if=/proc/<bound-pid>/mem bs=1 skip=<bound-address> count=32 2>/dev/null
```

The requester never accepts a PID, address, byte count, path, shell fragment,
or package from an Intent. The evidence log contains the distinct requester
and target UIDs/PIDs, process/package names, run/session IDs, root command exit
and UID, marker digests, output-drain state, and cleanup state. It does not log
the marker bytes.

## Offline build

Build artifacts must stay outside the checkout. The same keystore must sign
both APKs; otherwise the target's signature permission correctly rejects the
requester.

```bash
SDK="$HOME/Library/Android/sdk"
NDK="$SDK/ndk/28.2.13676358"
QA_DIR="$HOME/Library/Developer/MeoMeoPlayer/RootProbeCrossUid"
QA_KEYSTORE="$HOME/Library/Developer/MeoMeoPlayer/RootProbe/debug.keystore"
mkdir -p "$QA_DIR"

ANDROID_SDK_ROOT="$SDK" ANDROID_NDK_ROOT="$NDK" \
  GuestTools/RootProbeCrossUid/build.sh \
  --keystore "$QA_KEYSTORE" \
  --output-dir "$QA_DIR/20261025"
```

If the keystore does not exist, create the same disposable debug key used by
the existing RootProbe fixture. The build script does not install or launch
anything. It prints a SHA-256 for each APK and runs `apksigner verify`.

Install both artifacts into a disposable QA guest, with the target first:

```bash
adb install --no-incremental "$QA_DIR/20261025/MeoMeoRootProbeCrossUid-target.apk"
adb install --no-incremental "$QA_DIR/20261025/MeoMeoRootProbeCrossUid-requester.apk"
```

Launch only the requester. It has no diagnostic extras; it creates a fresh run
and performs one bounded attempt. Use the real MeoMeoRoot consent UI. A
successful log line is emitted as:

```text
ROOT_CROSS_UID_RESULT {"status":"root", ...}
```

The acceptance condition is `status:"root"`, `marker_match:true`,
`su_uid:0`, `target_distinct_uids:true`,
`target_distinct_pids:true`, `output_complete:true`, and
`memory_cleanup_status:"marker-release-confirmed"`. A plain root result or a
same-UID result is insufficient.

## Verification boundary

This artifact answers one narrow question: can an app-facing, user-consented
root command read a marker from a second, separately installed **owned QA
application UID** on the actual guest? It does not accept arbitrary process
identifiers or addresses, does not inspect a game, does not bypass Play
Integrity or other attestation, and does not prove third-party memory access.

The root daemon and SELinux policy are intentionally unchanged. The current
daemon authenticates the requester socket with `SO_PEERCRED`/`SO_PEERSEC`, binds
consent to the requesting UID/PID/connection, and executes the command in the
guest's configured root shell after consent. The base AOSP `su` policy is
outside this checkout, so a successful cross-UID result must be collected on
the actual guest. An AVC, `/proc/<pid>/mem` denial, missing consent, Binder
permission failure, or cleanup failure remains a failed/unsupported gate; it
must not be converted into a pass by broadening root policy for this probe.

Run host-only source tests before packaging:

```bash
GuestTools/RootProbeCrossUid/tests/run-tests.sh
```

Those tests cover the exact command shape, token/PID validation, binary output
length and header binding, distinct UID/PID enforcement, Binder peer PID
rejection, and the runner's package/result/mutation contracts. They do not
replace an actual guest run.

## Bounded live acceptance runner

The source tree also contains a session-fenced runner for the fixed QA build
staged at `/tmp/MeoMeoRootProbeCrossUid-20261025-r2`. It checks the managed
session and guest boot before every mutation, verifies the exact APK hashes and
shared signer certificate, requires both package IDs to be absent before
installation, and records the distinct installed UIDs. It accepts only the
requester's bounded result marker and never stores the marker bytes or raw
shell output.

Run the host-only artifact/session preflight first:

```bash
python3 GuestTools/RootProbeCrossUid/run-qa.py preflight \
  --session /path/to/managed-session.json \
  --verification-sdk /Users/nguyenducnhat/Library/Android/sdk \
  --output /path/to/qa-output
```

After reviewing `preflight.json`, run the bounded guest gate:

```bash
python3 GuestTools/RootProbeCrossUid/run-qa.py run \
  --session /path/to/managed-session.json \
  --verification-sdk /Users/nguyenducnhat/Library/Android/sdk \
  --output /path/to/qa-output \
  --wait-seconds 90
```

`--verification-sdk` is required and must name an absolute, non-symlink SDK
root containing `build-tools/aapt2` and `build-tools/apksigner`. It is used
only for read-only host APK package/signer verification. The selected session's
managed SDK remains the only source for ADB, and no SDK is inferred from the
environment or from `PATH`.

While the run reports `consent_wait.status` as
`waiting_for_manual_consent`, approve the request in the normal MeoMeoRoot
GUI. The runner never grants or denies root itself. It accepts only a
cross-UID result for these two owned packages, with distinct positive UIDs and
PIDs, `su_uid:0`, `su_exit:0`, matching marker digest, complete output drain,
and confirmed target-marker release.

Cleanup is deliberately conservative. In reverse install order, the runner
re-checks the exact APK hash and UID before force-stopping and uninstalling
each package. The host `apksigner` certificate is cryptographically bound to
that exact APK hash. If the guest explicitly exposes a signer SHA-256, it must
match; if `dumpsys package` omits the digest, the host hash/signer binding is
used instead. An explicit guest signer mismatch is rejected. The runner
uninstalls only a package that was absent at preflight and was installed by
this run with exact identity; an ambiguous or changed package is left
installed and reported as blocked, and cleanup cannot be reported as clean
while such a package remains. The runner does not
accept arbitrary ADB commands, package names, PIDs, addresses, paths, or shell
fragments from its CLI.
