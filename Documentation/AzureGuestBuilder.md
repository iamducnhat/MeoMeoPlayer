# Azure AOSP guest builder plan

This document describes a review-first Azure deployment for a dedicated Linux
builder used by MeoMeoPlayer's source-built Android guest. It is an ARM
resource-group template plus an operator runbook. The user has approved paid
provisioning of a separate D16ds_v5 builder, its UTC auto-shutdown, and teardown
limited to that dedicated resource group. The verified execution checkpoint
below records the current deployment; the command sequence later in this
document remains a reusable review template for a replacement builder.

## Verified execution checkpoint — 2026-10-16

Latest state: the full-image run failed SELinux neverallow checks at
`05:46:54 UTC`. The reviewed root-policy correction and an early
`sepolicy_neverallows` gate are prepared locally; neither has passed a new
Linux policy compilation yet. The fixed first shutdown deallocated the VM.

After explicit approval for a bounded two-hour retry, the exact existing VM
was started at approximately `10:17 UTC`, with a newly verified shutdown
deadline of `12:15 UTC`. Read-only SSH inspection at `10:18:14 UTC` found
the configured workspace, AOSP checkout, build output, and staged Google
inputs absent. The retry therefore did not stage sources, download AOSP, or
launch a guest build. The VM was immediately deallocated and Azure confirmed
`VM deallocated` at `10:19:04 UTC`.

The historical deployment used the Azure temporary resource disk for its
workspace; that workspace disappeared when the VM was deallocated. The
template is now revised for a persistent layout: a 1024 GiB
`StandardSSD_LRS` managed OS disk and a builder workspace on the same backing
filesystem as `/`. Cloud-init never formats, partitions, or mounts a disk; it
accepts the workspace only after confirming that backing relationship and at
least 400 GiB of free space. This is a reviewed infrastructure change. It does
not mean that a new Linux build, Android boot, Play Store service, root result,
or Play Integrity result has passed.

The older private provisioning helper still carries the historical 64 GiB and
temporary-workspace contract. It must be reviewed against this template before
any future deployment; it is not an alternative route and is not run by this
document.

The current operational VM was separately resized to the reviewed persistent
layout. A read-only preflight at approximately `2026-10-16T11:12:44Z` found
the persistent workspace on the OS-root backing, about 987.32 GiB free, 16
CPUs, and 62.78 GiB measured RAM; the verified Azure shutdown deadline is
`13:05 UTC`. This proves the storage and resource preconditions only. It does
not prove source staging, a completed Linux build, Android boot, root, Store,
Play Integrity, or game compatibility.

Azure CLI authentication and target-subscription selection were verified
against the exact Sonata target subscription. The subscription ID, credentials,
public IP, and private SSH material are intentionally not recorded here.

The dedicated paid deployment completed for VM `meomeo-builder` in `westus2`,
resource group
`meomeo-aosp-builder-20261016012204-fcff99`. The VM exposes 16 CPUs,
62.79 GiB measured RAM, and `600754540544` bytes of verified free temporary
disk. SSH host-key pinning was completed through authenticated Azure
RunCommand. `Microsoft.DevTestLab` is registered.

The owned bootstrap script completed at `2026-10-16T01:35Z` after the SIGPIPE-safe
producer handling was applied. The first deployment reported
`InvalidScheduleId`; recovery deallocated the exact owned VM, the schedule was
repaired to the canonical identifier, and the VM was restarted. The repaired
shutdown schedule was verified as enabled before that restart, with its stop
time set to `09:22 UTC` (`16:22` Vietnam time) on 2026-10-16; no schedule
extension was made.

At `2026-10-16T01:39:48Z`, run
`082ee7ae-e331-47d2-acf1-c044dcbeccae` entered `building` after remote
verification of all 79 staged entries. The job is initializing the exact pinned
Android 16 manifest. A private watcher polls this owned run and downloads only
a successful, hash-verified export; its deadline is `2026-10-16T09:20:00Z`,
before the fixed VM shutdown. The watcher does not extend the schedule or
create another VM. The execution record was written to the original local
output path `output/native/azure-builder-deployment.json`; that record is not
included in this source checkout.

The first sync ended with HTTP 429 failures in `external/trusty/musl` and
`kernel/prebuilts/common-modules/virtual-device/6.1/x86-64`. A bounded serial
repair of those exact two projects succeeded. The subsequent full cached sync
also succeeded, using 4 source-sync workers independently of the 12 compile
workers. Read-only verification found all 1,011 materialized projects present,
the exact manifest commit unchanged, no build lock, and 399 GiB free.

The second frozen run, `79392956-8664-4f20-a885-060ccbf414d3`, then stopped
while loading `envsetup.sh`: the calling script enabled nounset while AOSP
reads optional unset variables. The builder now scopes nounset compatibility
to each AOSP call while preserving the calling shell environment. Seventeen
focused shell/builder/remote-launcher tests passed.

The generated Google app imports now use `preprocessed: true` alongside
`presigned: true`, preserving the original signed APKs. Each import explicitly
disables uses-library enforcement and dex preoptimization for these external
prebuilts. Nine validator tests passed, including byte-identical APK staging.
This is a build integration setting; it does not verify Google service
acceptance. A new frozen run is staged from these reviewed source fixes;
the execution report below records its current identity and observed phase.
Run `a7c72bc5-5e69-4a51-b2c5-969dfdcacd79` verified all 79 staged entries,
completed the cached source sync, passed `envsetup` and `lunch`, and entered
the real `m -j12 aapt2 apksigner` build at approximately `02:19 UTC`.
Its Soong bootstrap then reported a real product integration failure: the
inherited generic system artifact contract rejected five product-owned root
files and the root property in `PRODUCT_SYSTEM_PROPERTIES`. The overlay now
lists only those five exact system paths in the product artifact allowlist
and declares the property in `PRODUCT_SYSTEM_EXT_PROPERTIES`. Global artifact
checks and SELinux policy remain enabled. Fresh run
`6849ffce-b641-451b-9314-52426121fe24` verified all 79 staged entries and was
launched with source inventory
`96266388a50e1b3f18747501c24638a7719174e37620ef23c1286cc346b85651`.
It must validate the product change through the real build.

The inherited board retains `PRODUCT_DEVICE=emu64a`; its product output is
`out/target/product/emu64a`, while the lunch/product identity remains
`meomeo_arm64`. The private watcher and guarded cleanup now agree on the
`emu64a` output directory. The watcher downloads a flat local product export;
the packager receives that downloaded local root. It never opens raw Linux
artifact paths on the Mac. The cleanup regression suite passed all 12 tests
after this path correction.

The next observed failure was a path representation mismatch after the host
tools and Google signing-lineage validation had succeeded: AOSP returns
`out/target/product/emu64a` as a relative path. The builder now normalizes that
value under the checkout, verifies the selected product/device, and records
both the raw and normalized paths in provenance. Run
`a9747eb4-bdee-4036-af82-3260004ec26d` verified 79 staged entries with inventory
`da5c4a6feec5f30b56031dcab9355d1351e088feaf455252ef20538ba7d5b7dc`,
passed that guard, and entered `m -j12 droid emu_img_zip` at `02:45:50 UTC`.
This is the full Android image build; its initial Ninja graph contains
156,025 steps. A completed image or guest boot is still pending.

The export reader accepts absolute Linux artifact paths only under the exact
owned `emu64a` product root and maps their basenames to the downloaded local
files. Eight regression tests cover relocation, conflicts and rejected paths.
The optional remote-launcher flag `--reuse-gms-from-run <UUID>` can copy the
Google bundle from an explicitly selected prior run instead of uploading it
again. It retains the complete new frozen inventory and verifies every copied
file before launch. The prior bundle is read only; copied files have independent
inodes and exact inventory modes, including a `0755` root under a restrictive
umask. Fourteen focused remote-launcher tests passed.

A later Google integration audit found that the XML filter discarded five
action-only `allow-implicit-broadcast` entries from the original Google
sysconfig. The validator now retains exactly those observed actions; unrelated
actions remain excluded. All nine validator tests passed and APK bytes remain
unchanged. Run `a9747eb4-bdee-4036-af82-3260004ec26d` was deliberately
interrupted through its exact Ninja PID at `03:34 UTC` to include this fix.
The wrapper recorded its actual nonzero return, released its lock, and its
entire Linux process session was verified quiet. Compiled output was preserved.
Cancellation is not recorded as a guest compiler failure.

Fresh run `9f7109bf-5233-44ef-90ba-084a2e116e0a` started at `03:35 UTC`
with source inventory
`c26e049173dbdfa5dd243e926bf2e98fbfe5649fa3bc536b29bf4ec0732fefb7`.
It verified all 79 staged entries and reused 14 independently copied Google
input files after hash verification. The cached source sync completed and the
build re-entered Soong bootstrap. New local watcher and finish-coordinator
states were verified fresh, with live processes, across subsequent polls.
The create-only restart checks now account for both state JSON files and the
coordinator's empty hidden run directory, so stale state cannot masquerade as
a successful helper startup. The fixed Azure shutdown remains unchanged.

The queued native smoke now uses the production default `1600 × 900` display,
checks a framework-resolved Store launch while root remains enabled, requires
one common Store PID across three samples, and saves a fresh MMAP frame after
launch. It retains ordinary-app root grant/revoke and fenced memory probes.
On failure, bounded private guest logcat is collected before cleanup. These
checks have compiled; their real managed-guest execution still awaits the
Linux image export. Sign-in, downloads and external service verdicts remain
separate unverified steps.

This checkpoint proves resource creation, host bootstrap, SSH host-key
pinning, provider registration, schedule state, verified staging, and AOSP job
launch. It does not claim a completed build, guest boot, working Play Store
service, app root acceptance, Play Integrity, or Liên Quân Mobile compatibility.

The current `AzureSonataHost` is deliberately outside this plan. Its recorded
preflight is 2 vCPU, about 16 GiB RAM, about 2.6 GiB free on `/`, and about 149
GiB free on its data filesystem. That is below the existing guest-build
preflight floors, so the template creates a separate VM and never resizes,
formats, or deletes the existing host. The captured record used for this
historical observation was `output/native/azure-builder-preflight.json`; it is
not included in this source checkout.

## What the template creates

[`Packaging/AzureGuestBuilder.json`](../Packaging/AzureGuestBuilder.json) is a
resource-group-scoped ARM template. Azure deployments at this scope do not
create their own resource group. The operator must first create a new,
uniquely named, dedicated resource group and then deploy the template into that
resource group. This boundary makes the final teardown target unambiguous.

The template creates exactly these resources in that new group:

- one `Standard_D16ds_v5` VM in `westus2`;
- one Canonical Ubuntu 24.04 LTS server image (`Canonical:ubuntu-24_04-lts:server:latest`);
- one 1024 GiB `StandardSSD_LRS` managed OS disk, with the builder workspace on
  that OS-root filesystem;
- one VNet (`10.42.0.0/16`) and a `10.42.0.0/24` builder subnet;
- one Standard, static IPv4 public IP, one NIC, and one network security group;
- one daily `Microsoft.DevTestLab/schedules` resource targeting this VM for
  `ComputeVmShutdownTask`.

`Standard_D16ds_v5` is the selected regular-priority size. Microsoft's Ddsv5
size table describes the Ddsv5 family and its local temporary storage; the
D16ds_v5 row supplies 16 vCPUs, 64 GiB memory, and 600 GiB local temporary
storage. That local storage remains ephemeral and is not used for the builder
workspace. The AOSP checkout and intermediate output are placed under the
persistent OS-root workspace; artifacts still must be exported before teardown.
See the
[Microsoft Ddsv5 size reference](https://learn.microsoft.com/en-us/azure/virtual-machines/sizes/general-purpose/ddsv5-series).

The ARM VM model, SSH public-key field, Ubuntu image reference, managed OS disk,
and diagnostics fields follow Microsoft's
[virtualMachines ARM reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.compute/2024-11-01/virtualmachines)
and [SSH-secured Linux VM template guidance](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/create-ssh-secured-vm-from-template).
The image reference is the Ubuntu 24.04 server offer documented by Microsoft;
the template does not copy an Android SDK image or a MuMu/BlueStacks asset.

## Inputs and safety boundaries

The template intentionally requires three deployment inputs rather than hiding
them in defaults:

- `adminPublicKey`: the OpenSSH public key only. The template contains no
  private-key field, password field, or password authentication path.
- `sshSourceCidr`: the operator's IPv4 CIDR, `/22` or narrower. Use the
  narrowest stable range available, normally `/32`. `0.0.0.0/0` is not an
  acceptable value. ARM parameter length validation cannot express CIDR
  semantics, so the operator must validate the value before deployment.
- `autoShutdownTimeUTC`: a four-digit `HHmm` UTC wall-clock deadline, for
  example `1800`. The template intentionally has no default, so an unattended
  deployment cannot silently omit its stop deadline.

The only custom inbound security rule is TCP 22 from `sshSourceCidr`. There are
no inbound ADB, HTTP, HTTPS, VNC, build, or debug ports, and the public IP has
no DNS label. Azure's normal NSG platform defaults still exist; the dedicated
VNet must not be shared with unrelated workloads. Outbound access remains
available for Ubuntu packages and the AOSP/repo transfer, so this is not an
egress-isolated build host.

The only ARM output is `sshTarget`, formatted as `azureuser@<public-ip>`. The
template does not output a private key, a password, an access token, a full
resource inventory, or a second connection route. The fixed `azureuser`
parameter is intentional: cloud-init uses the same account for `/srv` ownership
and the existing remote-build wrapper can use its SSH identity.

The managed OS disk is the workspace backing. Cloud-init never runs `mkfs`,
`fdisk`, or a mount command. It creates the workspace directory with mode
`2770`, owned by `azureuser`, then requires `findmnt` to report the same
backing source for the workspace and `/`, with at least 400 GiB free. A resource-disk mount,
an unrelated filesystem, or inadequate headroom fails before apt dependency
installation and does not write the workspace marker. The gate logs the
workspace source, mount target, root source, and free space only after the
positive persistent-root check passes. It does not format, partition, or mount
a disk, clone AOSP, start a build, install a guest, or claim that Android
booted.

## Cloud-init bootstrap

The `customData` payload first runs the persistent OS-root workspace gate, then runs
`apt-get update` and performs a read-only check that Ubuntu's `universe`
component is present and that every baseline package has an apt candidate. The
source check only passes readable paths that exist, so a Noble image may use
`/etc/apt/sources.list.d/ubuntu.sources` without requiring a legacy
`/etc/apt/sources.list`. It exits clearly when a component or candidate is
missing; it does not silently enable a repository or continue with a partial
host. It then installs a
conservative Ubuntu package baseline containing Git/Git LFS, Python, Java 17,
C/C++ build tools, archive/compression tools, XML/SSL/ncurses/zlib development
libraries, `rsync`, `jq`, and the commands required by the current remote guest
wrapper. It tries the distribution `repo` package first and falls back to the
official Google repo launcher URL only when the package is absent. The later
remote build provenance checks remain authoritative for the source tree and
artifacts; cloud-init is only host bootstrap.

The bootstrap runs with `pipefail` and consumes the complete output of the
`apt-cache` and `findmnt` producers before selecting the first matching value.
That detail prevents a large, valid command response from being misreported as
an exit-141 SIGPIPE failure when a short-lived `awk`/`head` consumer closes its
pipe early. The offline Azure tests include chatty producer fixtures to keep
this behavior covered without running apt, touching a disk, or connecting to
Azure.

Ubuntu images are cloud-init capable; see Microsoft's [Linux cloud-init
support](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/using-cloud-init).
A package or repository failure is a bootstrap failure to investigate, not a
reason to claim the guest builder is ready. No Google Play bundle, Android
system image, root broker, Play Integrity result, or game acceptance result is
created by this VM plan.

## Auto-shutdown semantics

Azure requires the schedule identifier `shutdown-computevm-<VM name>` for
this task. The template and operational verifier use that exact identifier.
The first live deployment on 2026-10-16 exposed `InvalidScheduleId` with an
arbitrary suffix despite successful ARM validation; recovery deallocated the
owned VM before its shutdown schedule was repaired. The schedule was then
repaired to the canonical identifier, enabled, and verified at 09:22 UTC
(16:22 Vietnam time) before the VM restart; no extension was made.

The schedule is a daily UTC wall-clock safety stop, not a calculated billing
cap. The deployment operator must select a time that is no later than 12 hours
after the deployment begins. If deployment starts after the selected wall-clock
time, the schedule's first stop can be the next day; choose the deadline with
that behavior in mind and verify it after deployment. The schedule repeats each
day until the resource group is deleted.

The template uses the documented `Microsoft.DevTestLab/schedules` resource for
an ordinary ARM VM outside Dev Test Labs: `dailyRecurrence`,
`ComputeVmShutdownTask`, `targetResourceId`, and `timeZoneId: UTC`. Microsoft's
[ARM schedule reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.devtestlab/schedules)
shows this resource shape for Azure Resource Manager VMs outside Dev Test Labs.
Microsoft's [VM auto-shutdown guide](https://learn.microsoft.com/en-us/azure/virtual-machines/auto-shutdown-vm)
also documents the equivalent `az vm auto-shutdown` operation and notes UTC as
the default timezone. `Microsoft.DevTestLab` is registered in the verified
checkpoint above. For any future replacement deployment, run this read-only
preflight and let deployment validation report any policy or registration
failure before the paid create step:

```sh
az provider show \
  --namespace Microsoft.DevTestLab \
  --query registrationState \
  --output tsv
```

## Template review CLI sequence

The commands in this section are a reusable review template for a future or
replacement builder. The current deployment is recorded in the verified
execution checkpoint above. Use the sequence only after reviewing the
template, confirming the subscription and quota, and explicitly approving paid
provisioning.

Choose a fresh resource group name. Do not reuse the resource group that owns
`AzureSonataHost`, and do not use a VM name already present in the chosen group.
The VM name is limited to 15 characters by the template; a new resource group
is the collision boundary for the derived NIC, VNet, NSG, public IP, and
schedule names.

```sh
# Fill these values after review; do not put a private key in any variable.
AZURE_RG='meomeo-aosp-builder-<utc-timestamp>-<short-unique-suffix>'
AZURE_LOCATION='westus2'
VM_NAME='meomeo-builder'
SSH_PUBLIC_KEY="$HOME/.ssh/id_ed25519.pub"
OPERATOR_CIDR='<your-public-ip>/32'
SHUTDOWN_UTC='1800'  # HHmm in UTC; select a fixed deadline within 12 hours

# Read-only local checks before any paid operation.
test -f "$SSH_PUBLIC_KEY"
case "$SHUTDOWN_UTC" in
  ([01][0-9][0-5][0-9]|2[0-3][0-5][0-9]) ;;
  (*) echo 'autoShutdownTimeUTC must be HHmm in the range 0000-2359' >&2; exit 2 ;;
esac

# This command is mutating and is covered by the approved dedicated-RG scope.
az group create \
  --name "$AZURE_RG" \
  --location "$AZURE_LOCATION" \
  --tags managed-by=MeoMeoPlayer purpose=aosp-guest-builder lifecycle=explicit-teardown

# Read-only ARM validation after the new RG exists.
az deployment group validate \
  --resource-group "$AZURE_RG" \
  --template-file Packaging/AzureGuestBuilder.json \
  --parameters \
    vmName="$VM_NAME" \
    adminPublicKey="$(cat "$SSH_PUBLIC_KEY")" \
    sshSourceCidr="$OPERATOR_CIDR" \
    autoShutdownTimeUTC="$SHUTDOWN_UTC"

# Paid VM/resource creation; run only after login, provider/quota checks, and review.
az deployment group create \
  --resource-group "$AZURE_RG" \
  --template-file Packaging/AzureGuestBuilder.json \
  --parameters \
    vmName="$VM_NAME" \
    adminPublicKey="$(cat "$SSH_PUBLIC_KEY")" \
    sshSourceCidr="$OPERATOR_CIDR" \
    autoShutdownTimeUTC="$SHUTDOWN_UTC" \
  --query properties.outputs.sshTarget.value \
  --output tsv
```

The validation command needs a subscription with the required provider/quota.
The operator should perform read-only checks for the
`Microsoft.DevTestLab` registration state and `Standard_D16ds_v5` availability
in `westus2` before any future paid create step. If validation fails, stop
before attempting a partial workaround or changing the existing host.

After the deployment returns its SSH target, configure the local SSH alias and
host-key policy expected by
[`Scripts/run-android-guest-remote.py`](RemoteGuestBuild.md). The existing
wrapper's preflight should confirm Linux x86_64, at least 64 GiB RAM, at least
400 GiB free on the selected remote-root filesystem, and its required commands
before any Google bundle or project input is transferred. The normal artifact
route is still the managed-system packager; this Azure template does not publish
or install a `.meomeosystem` package.

## Artifact and teardown order

The current template keeps the active workspace on the 1024 GiB managed OS
disk, so it survives an ordinary VM deallocation. The VM and that disk are
still deleted with the dedicated resource group. Keep build artifacts and
their provenance on the Mac or another approved persistent destination before
teardown. The historical 600 GiB local temporary disk was ephemeral and is the
reason the old `/mnt` retry could not be recovered. Download the guest output,
source/build manifests, hashes, and logs, then verify those files locally. A
successful command exit is not proof that Android booted or that Play Store,
root, Play Integrity, or Liên Quân Mobile accepted the device.

Only after the download and verification are complete, delete the dedicated
resource group by its exact new name:

```sh
az group delete --name "$AZURE_RG" --yes
```

Do not substitute the existing host's resource group, a subscription-wide
query, or a wildcard cleanup command. Group deletion removes only the VM, OS
disk, NIC, public IP, VNet, NSG, and schedule created by this plan. The template
and cloud-init contain no cleanup command and cannot delete a group on their
own.

## Cost reference

The local Azure Retail Prices API capture at
`output/native/azure-builder-price-options.json` was recorded on 2026-10-15
and listed West US 2 `Standard_D16ds_v5` regular PAYG at **USD 0.904 per VM
hour**. That capture is not included in this source checkout, so treat the
price as a historical point-in-time value:

- 8 hours: `8 × 0.904 = USD 7.232` for VM compute;
- 12 hours: `12 × 0.904 = USD 10.848` for VM compute.

Those figures exclude the 1024 GiB Standard SSD managed OS disk, Standard public
IPv4, outbound egress, taxes, and any other subscription charges. They are an
estimate from a retail-price capture, never a hard budget guarantee. Spot was
listed in the capture but is intentionally not selected because eviction would
make a long AOSP build less predictable. The public API query used for the
capture is the [Azure Retail Prices API](https://prices.azure.com/api/retail/prices?%24filter=serviceName%20eq%20%27Virtual%20Machines%27%20and%20armRegionName%20eq%20%27westus2%27%20and%20armSkuName%20eq%20%27Standard_D16ds_v5%27%20and%20priceType%20eq%20%27Consumption%27).

## Offline validation completed

The artifact checks below were completed locally before the Azure execution
checkpoint, without Azure CLI:

```sh
python3 -m json.tool Packaging/AzureGuestBuilder.json >/dev/null
```

The completed offline review checks that the template is valid JSON, has one
inbound SSH rule, has no password field, fixes the Ubuntu/D16ds_v5/1024 GiB OS
disk choices, binds the workspace to the persistent OS-root filesystem,
contains only the `sshTarget` output, includes the UTC shutdown resource, and
contains no `mkfs`, `fdisk`, or mount operation in cloud-init.
The synthetic test at
[`Tests/AzureGuestBuilder/test_azure_guest_builder.py`](../Tests/AzureGuestBuilder/test_azure_guest_builder.py)
extracts the embedded script, verifies single shell continuation slashes, and
runs it against mocked apt, mount, disk, and curl commands. It verifies that a
same-backing persistent root is accepted, a resource-disk workspace is
rejected, and the 400 GiB headroom gate rejects an inadequate root. The later verified
checkpoint records cloud provisioning, SSH host-key pinning, cloud-init
completion, provider registration, and schedule repair. It still records no
verified AOSP build result, emulator boot, Play Store/root/Play Integrity
result, or game acceptance result.
