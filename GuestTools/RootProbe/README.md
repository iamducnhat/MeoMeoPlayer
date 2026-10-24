# MeoMeo RootProbe consent QA

`RootProbe` is an ordinary application UID fixture. It has no platform
certificate, shared UID, privileged permission, or custom SELinux domain. Its
`su -c "id -u"` call therefore exercises the same authenticated app-facing
consent path that a normal guest application uses.

The probe keeps the historical five-second command bound by default. Consent
approval can take up to the daemon's 45-second pending-request window, so a QA
launch may pass the explicit `--es root_probe_command_timeout_ms 60000` extra.
The APK accepts only values from 1,000 through 60,000 ms; malformed or
out-of-range values fall back to 5,000 ms. The selected bound is emitted as
`command_timeout_ms` in the `ROOT_PROBE_RESULT` JSON log record.

## Build outside the repository

The build output and signing key belong outside the checkout. The normal
build uses the Android debug signing identity (`androiddebugkey`, password
`android`). Create one stable QA key once if this host does not already have
one, then reuse it for every consent run:

```bash
SDK="$HOME/Library/Android/sdk"
QA_DIR="$HOME/Library/Developer/MeoMeoPlayer/RootProbe"
QA_KEYSTORE="$QA_DIR/debug.keystore"
mkdir -p "$QA_DIR"
if [ ! -f "$QA_KEYSTORE" ]; then
  keytool -genkeypair \
    -keystore "$QA_KEYSTORE" \
    -storepass android \
    -keypass android \
    -alias androiddebugkey \
    -dname 'CN=Android Debug,O=Android,C=US' \
    -keyalg RSA -keysize 2048 -validity 10000 -noprompt
fi

ANDROID_SDK_ROOT="$SDK" GuestTools/RootProbe/build.sh \
  --keystore "$QA_KEYSTORE" \
  --output /tmp/MeoMeoRootProbe-consent.apk
```

The APK is still an ordinary app; signing it with the debug key does not give
it root or manager authority. Install it only in the disposable QA guest:

```bash
adb install --no-incremental /tmp/MeoMeoRootProbe-consent.apk
```

Use the isolated ADB server and serial selected for the current managed-guest
run. The examples below use `$ADB` and `$SERIAL` as placeholders; they do not
start, stop, reboot, or mutate a guest by themselves.

## Common launch and evidence commands

Start with root enabled and no persistent grant for the RootProbe UID. The
control commands require the product's trusted manager/root route:

```bash
ADB="adb -s $SERIAL"
PKG=dev.meomeoplayer.rootprobe
COMP="$PKG/.MainActivity"

$ADB shell /system/bin/meomeo-rootctl enable
$ADB shell pm list packages -U | grep "$PKG"
# Resolve the UID from the line above, then:
$ADB shell /system/bin/meomeo-rootctl revoke <ROOT_PROBE_UID>
$ADB logcat -c
```

Launch a consent request with the bounded QA wait:

```bash
NONCE="consent-$(date +%s)"
$ADB shell am force-stop "$PKG"
$ADB shell am start -W -n "$COMP" \
  --es root_probe_nonce "$NONCE" \
  --es root_probe_command_timeout_ms 60000
$ADB logcat -d -s RootProbe:V '*:S' | grep 'ROOT_PROBE_RESULT'
```

The manager dialog identifies the caller from the daemon's authenticated
pending record. It does not trust the activity extras for package, UID, or
PID. For a completed run, the JSON record should contain the requested nonce,
the RootProbe UID, `command_timeout_ms:60000`, and either `status:"root"` or
`status:"denied"`.

## Opt-in app-facing own-memory canary

The normal APK does not allocate or read a memory canary. An opt-in APK can
include the small arm64 JNI library and run one fixed, bounded read through the
same app-facing `su` connection that carries the consent decision. This is a
separate acceptance diagnostic; it does not change the default probe or the
manager-route diagnostic.

Build it outside the repository with the stable QA debug keystore:

```bash
SDK="$HOME/Library/Android/sdk"
NDK="${ANDROID_NDK_ROOT:?set ANDROID_NDK_ROOT to an Android NDK}"
QA_KEYSTORE="$HOME/Library/Developer/MeoMeoPlayer/RootProbe/debug.keystore"
ANDROID_SDK_ROOT="$SDK" ANDROID_NDK_ROOT="$NDK" \
  GuestTools/RootProbe/build.sh \
    --own-canary \
    --keystore "$QA_KEYSTORE" \
    --output "$HOME/Library/Developer/MeoMeoPlayer/RootProbe/MeoMeoRootProbe-own-canary.apk"
```

The APK is still an ordinary application. The native library allocates one
private page, writes a deterministic 32-byte marker, changes the page to
read-only, and keeps it alive for the process lifetime. The activity obtains
its own PID and native address internally. It accepts only the exact
`root_probe_memory=own-canary` mode; it never accepts a PID, address, length,
path, or shell command from an Intent.

After the user has approved the native consent prompt, the app sends one fixed
command through `su`:

```text
id -u; dd if=/proc/<own-pid>/mem bs=1 skip=<native-address> count=32 2>/dev/null
```

The UID check and canary read intentionally share one `su` connection so
**Allow once** is sufficient. The result is complete only when the command
returns UID 0, the process PID is still the same, the native page remains
intact, and all 32 returned bytes match the marker. The JSON result records
`memory_read_via:"app-facing-su"`, `memory_target_self:true`,
`memory_status:"complete"`, `memory_marker_match:true`, and the marker hash.
Denial, daemon consent expiry, local command timeout, disconnect, root disable,
setup failure, or a mismatched read are recorded as `not_attempted`, `timeout`,
`authorization_state_unknown`, `setup_failed`, or `failed`; none is converted
into a successful memory result. A daemon consent expiry is identified only by
the exact `root access request timed out without a decision` response. A local
`waitFor` deadline means the authorization state is unknown and is never
reported as a daemon consent timeout.

The proposed launch form is:

```bash
NONCE="own-canary-$(date +%s)"
$ADB shell am force-stop dev.meomeoplayer.rootprobe
$ADB shell am start -W \
  -n dev.meomeoplayer.rootprobe/.MainActivity \
  --es root_probe_nonce "$NONCE" \
  --es root_probe_memory own-canary \
  --es root_probe_command_timeout_ms 60000
$ADB logcat -d -s RootProbe:V '*:S' | grep 'ROOT_PROBE_RESULT'
```

This command is valid only for the APK built with `--own-canary`. A normal
RootProbe APK ignores the unknown memory mode and keeps its existing
`su -c id -u` behavior. The test must use the real MeoMeoRoot consent UI; an
ADB-root `/proc/<pid>/mem` read from the host is a separate capability and does
not satisfy this app-facing acceptance.

## Opt-in same-UID cross-process canary

The `--own-canary` APK also supports the explicit
`root_probe_memory=companion-canary` mode. It starts a private, non-exported
bound service in the second process `:root_target` under the same ordinary
application UID. The target creates one fresh `SecureRandom` 32-byte marker in
that process, places it in one private native page, changes the page to
read-only, and keeps the page alive while the controller remains bound.

Only the target PID, target address, target UID, target process name, and the
marker SHA-256 cross the private Binder. The controller does not accept a PID,
address, length, path, or shell command from an Intent. It constructs exactly
one fixed command internally:

```text
id -u; dd if=/proc/<target-pid>/mem bs=1 skip=<target-address> count=32 2>/dev/null
```

The result is complete only when the reader and target PIDs are distinct, both
processes remain alive, the root command returns UID 0, the page remains
intact, the output is exactly 32 bytes, and the returned-byte SHA-256 matches
the target's private marker digest. The log contains digests and bounded
metadata only; it never contains the marker bytes. The result uses
`memory_mode:"companion-canary"`, `memory_target_self:false`,
`memory_status:"complete"`, and `memory_marker_match:true` for a successful
read. This is a **same-UID cross-process** gate. It is not evidence of
cross-UID or arbitrary third-party process memory access.

The companion Binder uses a fixed interface descriptor, verifies the
transacted caller UID, reports the target process name from the running
service, and checks that name and UID on both sides of the read. A null
binding, binding death, disconnect, descriptor mismatch, or false transact
result fails closed. `su_output` is always one of the bounded summaries (even
when a successful read is followed by a validation exception); the 32-byte
command output is never serialized. `su_cleanup_status` records stream,
process, and bounded output-drain cleanup for the command timeout and
explicitly leaves descendant cleanup unverified. `memory_command_timed_out`
distinguishes a local deadline from `memory_timed_out`, which is reserved for
the daemon's exact consent-expiry signal. `memory_cleanup_status` separately
records whether the private target marker release was confirmed.

Build the companion-capable APK outside the repository with the stable QA
debug keystore:

```bash
SDK="$HOME/Library/Android/sdk"
NDK="${ANDROID_NDK_ROOT:?set ANDROID_NDK_ROOT to an Android NDK}"
QA_KEYSTORE="$HOME/Library/Developer/MeoMeoPlayer/RootProbe/debug.keystore"
ANDROID_SDK_ROOT="$SDK" ANDROID_NDK_ROOT="$NDK" \
  GuestTools/RootProbe/build.sh \
    --own-canary \
    --keystore "$QA_KEYSTORE" \
    --output "$HOME/Library/Developer/MeoMeoPlayer/RootProbe/MeoMeoRootProbe-companion-canary.apk"
```

The live QA runner must use a fresh nonce and a fresh target process for each
case:

```bash
NONCE="companion-canary-$(date +%s)"
$ADB shell am force-stop dev.meomeoplayer.rootprobe
$ADB shell am start -W \
  -n dev.meomeoplayer.rootprobe/.MainActivity \
  --es root_probe_nonce "$NONCE" \
  --es root_probe_memory companion-canary \
  --es root_probe_command_timeout_ms 60000
$ADB logcat -d -s RootProbe:V '*:S' | grep 'ROOT_PROBE_RESULT'
```

The **Allow once** case must require the companion-memory fields above; a
plain `status:"root"` or `su_uid:0` is insufficient. The **Deny** case must
leave `memory_status:"not_attempted"`, a nonzero `su_exit`, no UID 0, no
returned digest, and no persistent UID grant while the target remains alive.
The **daemon consent-expiry** case must leave the target alive, return a bounded
`memory_status:"timeout"` with no bytes or grant, and be reported as an
authorization timeout. If the local command deadline expires first, the result
must instead use `memory_status:"authorization_state_unknown"` and
`memory_command_timed_out:true`; it does not establish whether the daemon
eventually granted or denied the request. Denial and daemon timeout happen
before `meomeorootd` executes the command, so they are fail-closed
authorization gates rather than separate SELinux memory-denial evidence.

The current source transitions approved commands into the AOSP userdebug `su`
domain for the developer `/proc` and ptrace path, but the complete base AOSP
`su` policy is outside this checkout. A successful companion match on the
actual guest is therefore required before claiming cross-process behavior; an
AVC or permission failure remains a failed/unsupported gate and must not be
repaired by broadening policy for this QA probe.

## Manager-route rejection diagnostic (opt-in)

The ordinary app can also verify that it cannot reach the root manager's
decision or control routes. This is a separate diagnostic selected only by the
explicit `root_probe_protocol=manager-routes` extra; it does not replace the
normal `su` consent probe.

The diagnostic opens the daemon's real filesystem LocalSocket from the
RootProbe process, whose UID and SELinux peer are untrusted by design. It sends
one request for each of the manager-only routes: consent poll, consent wait,
consent decision, and control/status. The decision payload contains a synthetic
nonzero request ID and `AllowAlways` value solely to exercise the authorization
boundary. It does not target a real pending request. The diagnostic never sends
`RequestType::kRun`, never opens a consent dialog, never calls `rootctl`, and
never changes grant state.

Run it with a bounded per-route socket timeout:

```bash
NONCE="manager-routes-$(date +%s)"
$ADB shell am force-stop "$PKG"
$ADB shell am start -W -n "$COMP" \
  --es root_probe_nonce "$NONCE" \
  --es root_probe_protocol manager-routes \
  --el root_probe_protocol_timeout_ms 2000
$ADB logcat -d -s RootProbe:V '*:S' | grep 'ROOT_PROBE_PROTOCOL_RESULT'
```

The expected JSON record has `status:"manager_routes_rejected"` and four
route entries with `status:"rejected"`. Each response is the daemon's
manager-only error (`root consent polling requires the MeoMeoRoot manager`,
`root consent waiting requires the MeoMeoRoot manager`, `root consent decisions
require the MeoMeoRoot manager`, or `root control requires the MeoMeoRoot
manager`). `caller_uid` records the actual ordinary app UID; it is not taken
from the launch extras.

Interpret a non-success result as follows:

- `transport_error`: the socket was unavailable, unreadable, timed out, or
  returned an invalid frame. This is not evidence that the authorization policy
  rejected the caller.
- `policy_or_protocol_error`: the daemon returned an error that did not match
  the manager-only contract. Inspect the daemon/image protocol revision.
- `unexpected_response`: a status, exit, output, or consent response arrived
  where manager rejection was required. Treat this as an authorization-gate
  failure until investigated.
- `manager_route_probe_failed`: at least one route was not rejected. This is a
  gate failure, not a root grant result; the diagnostic still never runs a
  root command.

The timeout extra accepts 250 through 5,000 ms and defaults to 2,000 ms. The
result is logged with the separate `ROOT_PROBE_PROTOCOL_RESULT` marker so the
normal `ROOT_PROBE_RESULT` consent acceptance parser cannot mistake this
diagnostic for a successful or denied `su` run.

## Consent cases

For each case, clear any previous UID grant first. The dialog is shown by the
boot-started MeoMeoRoot consent service; opening the manager manually is not a
precondition.

### Allow once

Launch the request above and press **Allow once**. The probe should report
`status:"root"` and `su_uid:0`. A subsequent request after the connection has
ended must show the dialog again, and `meomeo-rootctl status` must not list the
RootProbe UID.

### Always allow

Launch the request and press **Always allow**. The current request should
report `status:"root"`; then:

```bash
$ADB shell /system/bin/meomeo-rootctl status
$ADB shell am force-stop "$PKG"
$ADB shell am start -W -n "$COMP" --es root_probe_nonce always-follow-up
$ADB logcat -d -s RootProbe:V '*:S' | grep 'ROOT_PROBE_RESULT'
```

The status output must contain the RootProbe UID and the follow-up request
must complete without a second dialog. Revoke the UID after the case.

### Deny

Launch with the 60-second QA bound and press **Deny**. The record must report
`status:"denied"`, a nonzero `su_exit`, and no `su_uid:0`. The UID must not
appear in `meomeo-rootctl status`.

### Timeout or dismissal

Launch with the 60-second QA bound and leave the dialog untouched until the
daemon's 45-second request lifetime expires. The probe must finish with
`status:"denied"`; dismissal and timeout never create a persistent grant.
The 60-second app bound is only a test harness allowance and is not a root
authorization.

### Requesting-app disconnect

Launch a request, then stop the requesting app while the dialog is pending:

```bash
$ADB shell am force-stop "$PKG"
$ADB shell /system/bin/meomeo-rootctl status
```

The daemon must clear the pending request, terminate the waiting `su` path,
and leave the UID ungranted. The manager may close the dialog or return to its
waiting state.

### Global root disable

Launch a request and, while its dialog is pending, disable root from the
trusted control route:

```bash
$ADB shell /system/bin/meomeo-rootctl disable
$ADB shell /system/bin/meomeo-rootctl status
```

The pending request must be denied and no UID grant may be created. Re-enable
root only after recording the result:

```bash
$ADB shell /system/bin/meomeo-rootctl enable
```

These commands are a QA procedure, not a claim that a guest has passed live
runtime acceptance. Record the boot ID, APK hash, manager build, guest image
hash, and the complete bounded `RootProbe`/framework log evidence with each
run.
