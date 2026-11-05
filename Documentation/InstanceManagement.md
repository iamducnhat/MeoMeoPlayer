# Instance management and cloning

The manager owns the instance library. Each player runs under a separate app
identity. The library supports launch/open, stop, rename, favorites, search,
sorting and batch actions. Visual review and runtime acceptance are checked
separately from this operation contract.

## Clone with apps and data

`AndroidInstanceCloner` copies a stopped Android instance and its persistent
userdata, which holds installed applications, app data, settings and account
records. Some apps may ask the user to sign in again if their credentials are
bound to device-specific keys or server-side device identity. The copy gets a
new host instance UUID, AVD name and storage path. Guest data is copied, so
this operation does not guarantee a fresh Android identity.

Cloning runs outside the main actor. A short catalog transaction captures the
source, then the disk copy proceeds without holding the catalog lock. A final
transaction checks that the source record has not changed before publishing
the clone. A running source, a held launch lease or uncertain session metadata
prevents the operation.

On APFS, the copy uses copy-on-write file cloning when available. This avoids
an immediate full disk copy while preserving independent writes. Other
supported filesystems fall back to a regular independent copy. There is no
promise of a fixed copy duration or disk saving: those depend on the files,
filesystem and subsequent writes.

The clone cold-boots. Quick Boot snapshots, host ADB keys, session metadata,
ports, logs and temporary caches are not copied. The engine's
`version_num.cache` is retained: despite its name, a missing or changed value
causes this engine to recreate writable disk overlays. The validated managed
image binding is retained as well. Relative QCOW2 backing chains must stay
inside the copied AVD. Absolute or escaping backing paths are refused rather
than silently sharing the source disk.

Staging directories and transaction journals allow rollback and recovery.
Recovery preserves committed instances and skips a destination with an active
lease. Failed publication must not leave a visible half-created device.

## New from these settings

This action creates a fresh device configuration. It does not copy apps,
accounts or userdata. It is labeled separately from Clone with Apps & Data.

## Delete and reset

Delete removes only the selected stopped instance and its owned runtime and
per-instance app artifacts. Reset clears Android data for the selected stopped
instance. Both require a native confirmation. Active or cloning devices are
refused, and cancelling the confirmation leaves data unchanged.

## Verification

The current pure tests cover independent writes, active/stale source refusal,
QCOW2 backing containment, source-catalog changes, rollback and journal
recovery. Model tests cover rename/favorites, cancellation, active-operation
guards and instance-owned cleanup.

On 6 November 2026, an isolated Android 16 AOSP run passed source cold restart,
cloning, clone boot and source restart. The clone retained an installed test
app, a userdata marker and a Settings value. Changes to those values and app
removal in the clone did not alter the source. The run used Host GPU, 2 CPUs,
2048 MB RAM and Quick Boot disabled. Its receipt is retained outside the repo
under QA run `b3a6a6bd-7f4c-48a7-9c5a-3ba227a89da1`.

A second run, `9de2768e-73fd-4a77-987c-a4b0c2913efb`, passed the same real
guest sequence in 143.161 seconds using `AndroidRuntime.stop` directly, with no
test-side flush. The runtime drains package-manager work and syncs the guest
before asking the engine to stop. Both active and adopted stop paths have a
bounded durability barrier; a timeout or termination escalation leaves an
unverified receipt and still allows the host to stop the guest.

Cloning a booted AVD requires its matching verified stop receipt. A new start
invalidates the previous receipt before QEMU can touch the disks. For a legacy
instance without that receipt, the error asks the user to start and stop the
source once with the current app before cloning.

These AOSP tests prove copied app, marker and Settings persistence and
independent writes in the tested profile. They do not prove every app's
accounts, device-bound keys or Google sessions survive a clone, or validate
visible GPU presentation; the runtime test was headless.
