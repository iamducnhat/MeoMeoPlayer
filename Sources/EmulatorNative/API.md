# EmulatorNative public API

`EmulatorNative` is the independent QEMU/HVF bring-up boundary. It is not an
adapter around the Android SDK emulator and it never accepts an AVD name or an
`-avd` launch option.

```swift
let manifest = NativeArtifactManifest(
    kind: .linuxBringup,
    maturity: .probe,
    engine: NativeArtifactFile(relativePath: "qemu-system-aarch64", sha256: engineHash, executable: true),
    kernel: NativeArtifactFile(relativePath: "Image", sha256: kernelHash),
    engineProvenance: NativeEngineProvenance(
        sourceURL: "https://gitlab.com/qemu-project/qemu",
        revision: revision,
        build: NativeBuildProvenance(builder: builder, toolchain: toolchain, buildID: buildID)
    ),
    evidence: NativeArtifactEvidence(capabilities: [.qmpControl, .serialConsole])
)

let plan = try NativeLaunchPlan.make(
    manifest: manifest,
    artifactRoot: root,
    cpuCount: 4,
    memoryMiB: 4096,
    startPaused: true
)

let qmp = try NativeQMPClient.connect(socketPath: plan.qmpSocket)
let status = try qmp.queryStatus()
let bytes = try qmp.readPhysicalMemory(
    address: 0x4000_0000,
    length: 4096,
    approvedRanges: plan.approvedPhysicalMemory // ARM virt RAM begins at 0x4000_0000
)
```

The plan owns one UUID epoch, a short private runtime directory, a QMP Unix
socket, a serial log, and an explicit physical RAM approval range. `pmemsave`
output is temporary and is checked for its exact requested length. The API
does not expose guest process virtual memory as if it were physical RAM.

The manifest evidence is descriptive. There is no `androidReady` flag and
validation never manufactures one; Android boot, root, display, and game
compatibility remain separately observed facts.

A manifest can optionally declare `diskTool` as a hashed executable artifact
such as the same source build's `qemu-img`. Given a validated disk, prepare an
instance overlay with:

```swift
let validation = try manifest.validate(at: root)
let overlay = try NativeDiskOverlay.create(
    from: validation.disks[0],
    validation: validation,
    runtimeDirectory: plan.runtimeDirectory,
    timeout: 10
)
```

The directory must be new or already private (`0700`); existing overlays are
never replaced. The result's `overlayURL` is writable instance data, while its
`baseURL` remains an artifact. `NativeLaunchPlan` still attaches manifest disks
read-only; overlay attachment to the Android provider is a separate integration
step. `MeoMeoRuntime disk-smoke` exercises a disposable overlay with a real
QEMU write and readback.
