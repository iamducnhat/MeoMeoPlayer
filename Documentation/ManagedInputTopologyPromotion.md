# Managed mixed-input promotion

The managed Android package uses the stock input topology unless an external,
hash-bound promotion receipt is accepted by the package loader. The receipt is
kept beside the package using the package stem
(`MeoMeoAndroid.input-topology.json` for
`MeoMeoAndroid.meomeosystem`) and is never read from package contents. This
prevents an image from enabling host launch arguments by adding a file to its
own inventory.

The current schema is
`meomeoplayer.managed-host-input-topology-promotion.v1`. A receipt binds all
of the following to the loader-verified package:

- `release_id`
- the raw `system.json` digest (`manifest_sha256`)
- the manifest's host provenance digest (`host_provenance_sha256`)
- the engine digest (`engine_sha256`)
- the deterministic image inventory digest (`image_inventory_sha256`)

The receipt also names an independently stored evidence file and records its
SHA-256. The loader re-reads and decodes that file on every launch. Evidence
must use schema `meomeoplayer.input-topology-evidence.v1` and pass the narrow
promotion gates that are actually measured by the QA run:

- Host GPU is active.
- A pointer device reports `REL_WHEEL`.
- Eleven explicit multitouch devices are present.
- Tap, drag, keyboard, and restart lifecycle checks pass.

`explicit_mixed_input_v1` assigns the eleven touch devices to the host launch
policy and appends the reviewed Virtio mouse feature override plus explicit
QEMU touch devices. `native_mixed_input_v1` reserves the same capability for a
future engine that owns those devices itself; its host launch path appends the
feature override without duplicating `-device` arguments. The current QA
selector remains an opt-in A/B path only. It cannot affect an unmanaged
distribution and it cannot create a production capability by itself.

During ordinary loader discovery, unknown receipt schemas are ignored and
retain stock behavior. A recognized schema with an invalid identity, evidence
hash, path, or gate fails closed. The explicit installer receipt parameter
rejects an unsupported schema because that argument is an intentional
acceptance request.
The installer moves an old input receipt to the same tokenized rollback area
as the package and does not discover or publish one for an ordinary package
replacement. That prevents a stale capability from following a new image.
An explicitly accepted input receipt may be supplied to the managed installer
alongside the graphics receipt; the installer validates it against the source
and copied staging package, publishes the exact receipt beside the destination
package as part of the same rollback transaction, and revalidates it after the
move. At this explicit import boundary, `evidence_path` may be an existing
absolute regular file or a basename beside the supplied receipt. Relative paths
with directory components, traversal, or symlinks are rejected. The bounded,
hash-verified evidence is copied to the data directory's
`InputTopologyEvidence/<sha256>.json` store, made read-only, and the published
receipt changes only `evidence_path` to that durable location. An existing
hash-addressed evidence file is reused only when its bounded contents match;
it is never overwritten or removed during rollback. Ordinary loader discovery
requires an absolute evidence path and rejects relative paths rather than
resolving them against the process working directory. The receipt's
independently stored evidence file is never copied into the package. The final
QA/promotion workflow must create a fresh receipt bound to the exact installed
package. The runtime loader does not manufacture a production receipt during
startup.
