# MeoMeoRoot guest component

This directory contains the source that the Linux AOSP build stages into the
fixed `meomeo_arm64` product. It owns the native root broker, client, helper,
protocol header, and host protocol test. The `RootManager` Android manifest and
Java UI remain in the product overlay so the app source and its SELinux label
are staged as one reviewed product component; there is deliberately no second
RootManager tree here.

The root contract is intentionally explicit:

* `meomeorootd` is an init service running as UID 0. Approved commands enter
  the visible AOSP `su` userdebug SELinux domain through
  `/system/bin/meomeo-root-shell`, labelled with AOSP's public `shell_exec`
  entrypoint type; the resulting domain carries ptrace/`/proc` access for a
  developer memory inspector.
* `/system/bin/su -c COMMAND` requests a root shell command over the daemon's
  Unix socket. It is not a setuid binary and cannot bypass a disabled root
  property.
* `/system/bin/meomeo-rootctl enable|disable|grant UID|revoke UID|status` is
  the host-facing control surface. `status` emits JSON with `enabled`,
  `root_only`, `root_visible` and the granted UID list.
* `MeoMeoRoot` is the in-guest consent screen. It toggles the same running
  guest and does not reboot or change an image/profile.
* Requests are isolated per connection, incomplete frames time out after 30
  seconds, and a command is capped at ten minutes. Disconnecting the client
  kills the command process group so a cancelled root shell is not left behind.
* An ungranted app request is held in one root-owned pending-consent slot for
  at most 45 seconds. `MeoMeoRoot` keeps a narrow foreground consent service
  alive after boot and uses the authenticated `--consent-wait` daemon socket
  request instead of repeatedly forking a polling client. The service passes
  the already-announced request ID back to the daemon, so it waits for that
  request to be decided or cleared instead of rediscovering it in a hot loop.
  Publication, decision, disconnect cleanup and expiry wake the bounded wait;
  timeout reopens one wait with no high-frequency loop. The service displays a
  native Allow once / Always allow / Deny dialog and keeps a notification
  fallback if Android rejects a background activity launch. It never trusts an
  activity extra for caller identity. A decision is bound to the daemon-
  generated request ID and the original caller process. Disconnect, timeout,
  denial, root disable, or a stale UID leaves the caller denied and does not
  create a grant.

Google packages are not part of this directory. A Linux build may stage an
operator-provided bundle through `MEOMEOPLAYER_GMS_BUNDLE`; see
`GuestOS/README.md` and `Scripts/validate-meomeo-gms-bundle.py` for the fixed
three-role contract and signing-lineage checks.
