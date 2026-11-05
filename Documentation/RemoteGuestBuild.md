# Remote Linux Android guest build

`Scripts/run-android-guest-remote.py` is the review-first handoff for the
Linux-only AOSP guest build. It is a transport and lifecycle wrapper around the
existing pinned `Scripts/build-android-guest.sh`; it does not implement a new
Android guest and it does not boot one.

The launcher has three explicit distribution modes. The default Google route
requires an operator-provided, lineage-reviewed bundle and passes
`--gms-bundle` to the builder. `--aosp-only` is the installable Google-free
route: it passes the builder's actual `--aosp-only` flag, stages no Google
directory, and records the launcher mode `distribution_mode=aosp-only` with
`google_bundle_status=EXCLUDED_FROM_BUILD`; the builder's guest provenance
identifies that distribution as `AOSP_ONLY`. `--development-without-google` is
the explicit root-only engineering route; it also stages no Google input but
records the launcher mode `distribution_mode=development-without-google` with
`google_bundle_status=NOT_PROVIDED`, so it remains excluded from ordinary
installation. The three modes are mutually exclusive. A Google bundle or
`--reuse-gms-from-run` cannot be combined with either Google-free mode.

The command requires an explicit SSH alias and an absolute remote root. The
normal invocation is a dry-run, so creating a plan never opens SSH. A real
operation requires `--execute`:

Set `MEOMEO_REMOTE_ROOT` to an absolute writable workspace on the builder.
The example value below is a placeholder; use a directory on the target host
with enough space for the AOSP build.

```sh
MEOMEO_REMOTE_ROOT=/path/to/remote/workspace
Scripts/run-android-guest-remote.py \
  --host-ssh-alias meomeo-linux-builder \
  --identity-file /absolute/path/to/known/local/key \
  --ssh-known-hosts-file /absolute/path/to/private/builder-known_hosts \
  --remote-root "$MEOMEO_REMOTE_ROOT" \
  --gms-bundle /absolute/path/to/google-services-bundle-api36-arm64 \
  --jobs 2 \
  --run-id 123e4567-e89b-12d3-a456-426614174000
```

An AOSP-only run omits both the bundle and any reuse option:

```sh
MEOMEO_REMOTE_ROOT=/path/to/remote/workspace
Scripts/run-android-guest-remote.py \
  --host-ssh-alias meomeo-linux-builder \
  --identity-file /absolute/path/to/known/local/key \
  --ssh-known-hosts-file /absolute/path/to/private/builder-known_hosts \
  --remote-root "$MEOMEO_REMOTE_ROOT" \
  --aosp-only \
  --jobs 2 \
  --run-id 123e4567-e89b-12d3-a456-426614174000
```

The key remains on the Mac and is passed as an `ssh -i` argument. Its contents
are never copied into the staging archive, sent as a remote file, or printed by
the launcher. The SSH configuration must already contain the alias and its host
key must already be trusted. The launcher uses `BatchMode=yes`,
`StrictHostKeyChecking=yes`, and `ConnectTimeout=5`; it does not prompt for a
password or accept a new host key. For a newly provisioned builder, pass
`--ssh-known-hosts-file` with an existing absolute, regular, non-symlink file
containing the authenticated host key. That file is forwarded as
`-o UserKnownHostsFile=...` for every SSH call, including the source-transfer
tar stream, preflight, status, launch and resume calls. Omitting the option
keeps the normal OpenSSH `known_hosts` lookup and does not overwrite the user's
existing host records.

For the Google mode, the local Google directory is required for a new run. It
must be the operator-provided, lineage-reviewed bundle accepted by
`Scripts/validate-meomeo-gms-bundle.py`: `bundle.json` declares the three fixed
roles (`com.android.vending`, `com.google.android.gms`, and
`com.google.android.gsf`), their hashes and signer certificates, and
`signing_lineage_verified=true`. The launcher rejects a missing, symlinked or
structurally invalid bundle before transport. It computes one deterministic
inventory over the guest sources and the complete Google directory; the remote
inventory must produce the same SHA-256 before the AOSP script starts. The
Google-free modes compute the same source inventory without adding an
`inputs/google-bundle` tree and fail closed if a reuse receipt or bundle is
present.

The remote host is checked with a read-only Python preflight before any staging
write. It must report Linux x86_64, a nominal 64 GiB RAM allocation with
`MemTotal` measured in exact bytes at or above 95% of that nominal value, at
least 400 GiB free on the supplied remote-root filesystem, and the commands
required by the pinned build (`repo`, `git`, `python3`, `sha256sum`, `df`, `awk`,
`find`, `bash`, `tar`, `java`, and `javac`). The preflight records nominal,
observed, allowance, and required RAM bytes; a roughly 62 GiB `MemTotal` on a
64 GiB Azure-class VM can therefore pass, while a 16 GiB host remains rejected
even when its disk and tools are valid. Floors can be raised or explicitly
overridden for a separately measured builder with `--min-ram-gib` and
`--min-free-gib`; the defaults are deliberately above a small cloud VM. A
preflight failure stops before any Google bundle or project source is
transferred. The launcher never installs packages, invokes `sudo`, provisions a
cloud host, or modifies the host's SSH configuration.

The transfer is intentionally narrow. A new run receives only these project
inputs:

- `GuestOS/`;
- `GuestTools/`;
- `Scripts/build-android-guest.sh`;
- `Scripts/validate-meomeo-gms-bundle.py`;
- `Scripts/inspect-apk-lineage.java`;
- in Google mode, the exact external Google bundle under the run's
  `inputs/google-bundle/`; Google-free modes contain no Google input;
- small run-owned provenance and wrapper files used to verify and launch the
  operation.

The launcher does not stage the rest of the repository, credentials, the local
Android SDK, a host engine, a full SDK image, an AVD, userdata, or an existing
AOSP checkout. The AOSP source root is a separate persistent path:

```text
<remote-root>/aosp-android-16/
```

`build-android-guest.sh` owns the pinned AOSP sync/build in that path. The
source root is intentionally outside the per-run directory so a later run can
resume an existing pinned checkout without replacing it. The script's own
marker and manifest checks remain authoritative; this wrapper does not bypass
them.

Each run is placed in a new 0700 UUID directory and is create-only:

```text
<remote-root>/meomeoplayer-guest-builds/<run-uuid>/
  source/                         # only the selected project inputs
  inputs/                         # empty for Google-free modes; Google mode has google-bundle/
  provenance/source-inventory.json
  provenance/verify-source.py
  provenance/remote-build.py
  provenance/source-verification-<attempt>.json
  status.json
  build.pid
  build.log
```

The remote verifier compares file kind, mode, size, symlink target and SHA-256
for every staged path, binds the inventory's distribution mode and Google status
to the generated verifier and builder command, then checks that `source/` and
`inputs/` contain no extra top-level entries. The remote build wrapper invokes
only the staged `build-android-guest.sh` by an argument list; it does not
execute a path supplied by a status report or an artifact. The build log
remains on the remote host and status polling returns only a bounded tail of
it. A persistent owner lock prevents two runs from mutating the same AOSP
checkout at once.

The launcher returns after starting the remote build unless `--watch-seconds`
is supplied. The watch duration is capped at one hour and polling defaults to
five seconds. A status can be read without relaunching or overwriting the run:

```sh
MEOMEO_REMOTE_ROOT=/path/to/remote/workspace
Scripts/run-android-guest-remote.py \
  --host-ssh-alias meomeo-linux-builder \
  --identity-file /absolute/path/to/known/local/key \
  --ssh-known-hosts-file /absolute/path/to/private/builder-known_hosts \
  --remote-root "$MEOMEO_REMOTE_ROOT" \
  --status 123e4567-e89b-12d3-a456-426614174000 \
  --execute
```

A failed or interrupted build can be resumed after the host is made healthy:

```sh
MEOMEO_REMOTE_ROOT=/path/to/remote/workspace
Scripts/run-android-guest-remote.py \
  --host-ssh-alias meomeo-linux-builder \
  --identity-file /absolute/path/to/known/local/key \
  --ssh-known-hosts-file /absolute/path/to/private/builder-known_hosts \
  --remote-root "$MEOMEO_REMOTE_ROOT" \
  --resume 123e4567-e89b-12d3-a456-426614174000 \
  --execute
```

Resume uses the existing run's source inventory and AOSP root. It does not
re-transfer or replace the staged tree, and it does not delete a partial
checkout, an output, a log or a status record. If the per-run source transfer
itself was interrupted, inspect the retained run and start a fresh UUID after
resolving the cause; the tool does not guess whether a partial archive is safe
to overwrite.

A successful wrapper state is named
`succeeded_build_not_boot_verified`. It means the pinned Linux command exited
zero and its build artifacts/provenance are available for the next packaging
step. It does not mean that an Android guest booted, that same-guest root was
exercised, or that Play Store, Play Integrity, Liên Quân Mobile, or any external
service accepted the device. Those remain separate managed-package acceptance
checks. The resulting Linux output must still be passed through the normal
managed-system packager and its provenance gates; this remote launcher never
publishes or installs a `.meomeosystem` package.

The `--aosp-only` result is eligible for the separate AOSP distribution audit
only after the builder and managed packager validate its image bindings. The
engineering `--development-without-google` result is deliberately not eligible
for ordinary installation even though it is Google-free.

The route has local synthetic tests at
`Tests/GuestRemoteBuild/test_run_android_guest_remote.py`. They exercise the
default no-SSH dry-run, shell-argument quoting, the exact 64 GiB/62 GiB versus
16 GiB RAM boundary with valid disk/tools, failed-preflight short-circuit,
missing-Google rejection, mutually exclusive mode arguments, explicit
AOSP-only/development command generation, Google-free staging without an
`inputs/google-bundle` tree, Google-bundle reuse guards and tar/inventory
verification round-trips. They use temporary inputs and do not connect to a
host, provision resources, run AOSP, start a VM or change app settings.
