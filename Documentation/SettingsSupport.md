# Settings catalog support

The bundled settings catalog is a typed description of MeoMeoPlayer controls. It is
used by the generic Advanced view; the native settings panels remain
responsible for the controls that have a dedicated product flow. The catalog
is separate from the emulator execution plan so a visible setting still cannot
be mistaken for a working Android feature.

`SettingsCatalog.load(data:)` decodes `Resources/settings-catalog.json` into `CatalogGroup` and `SettingDescriptor` values. Every descriptor has a stable `id`, a fully qualified `key` (`group.id.setting_id`), its `group`, an English `title` and `description`, a typed `valueType`, JSON-preserving `default`, typed `options` and `range`, `mutability`, an `applyPhase`, and an `applicationCapability`.

The capability values have a strict meaning. A catalog entry describes a
control or observation; it does not authorize a new runtime to bypass the
managed package boundary:

- `implemented` means the current MeoMeoPlayer runtime has a real application path for the value and can report failure. It is not a promise that a third-party game accepts the resulting device.
- `configOnly` means the value is a valid configuration input or profile field, but the catalog does not claim that this descriptor is wired through to the Android guest. The managed runtime consumes only the settings with an explicit per-instance integration path after the verified package is loaded; other catalog values still need their guest, framework, HAL or provider integration.
- `providerObservation` means the value is read-only evidence from Android, ADB, a guest service, Google Play services, or another provider. It may be `unknown` or unavailable at runtime.
- `unavailable` means the current product has no application path. Examples include process writes/injection, autonomous gameplay decisions, FPS unlock controls, and editable trust or attestation verdicts. User-authored input playback is described separately as an implemented read-only capability.

The repository now contains the main managed runtime paths:
`ManagedAndroidSystem` verifies one immutable `.meomeosystem` package;
`AndroidRuntime` prepares and owns per-instance userdata bound to that package;
`DisplayBridge`/`RuntimeBridge` carries the native frame and input boundary;
and `ADBClient` scopes the package's ADB, root status, process/maps diagnostics,
and fenced read-only memory operations to one session. A narrow SDK-backed
compatibility path may recover an already-owned legacy session for engineering
diagnosis, but it is not a new-device product route. Editable controls that
still need a guest framework/HAL, service, or provider integration remain
`configOnly`; read-only verdicts and identifier observations use
`providerObservation`; blocked controls use `unavailable`.

The catalog does not label a build fingerprint, IMEI, serial, MAC address,
Google certificate, Play Integrity verdict, or DRM level as effective merely
because an editable profile contains a value. A model preset and desired IMEI
are configuration inputs; the managed guest path does not claim to rewrite the
framework/HAL identity exposed to every app. A successful root
observation also does not prove that Google Play Integrity or a game server
will accept the guest.

The `default` field is decoded as `JSONValue`, so booleans, numbers, strings, `null`, arrays, and structured objects retain their shape. An option is `{ "value": ..., "title": ... }`; a range keeps JSON bounds so a logical bound such as `host_memory_budget_mib` is not turned into a fabricated fixed number.

## Runtime classification

| Surface | Catalog treatment | Required implementation boundary |
| --- | --- | --- |
| Host CPU/RAM/window/storage configuration | `configOnly` for descriptors that are not yet bound; the managed package and per-instance userdata consume only explicitly integrated fields | macOS host control plane, managed package binding, per-instance config, and restart acknowledgement |
| Android guest ABI, page size, SELinux and verified boot | `configOnly` for requested metadata; `providerObservation` for effective state | Verified package manifest/guest metadata and observed guest boot evidence; this is not an external SDK/image chooser |
| Root and same-session memory reading | `configOnly` for policy; `providerObservation` for health/status | Same-guest root-capable package, guest permissions, bounded read-only `/proc` path and session fencing |
| ADB/logcat and display diagnostics | `configOnly` for requested modes; `providerObservation` for status | Package-provided platform-tools/ADB, authenticated runtime transport, and guest permissions |
| Per-device Android font scale | `implemented` for `0.85...2.0` saved profile values | Native Display settings picker, private session-bound ADB `settings` write, and startup readback; a mismatch fails startup instead of silently clamping |
| Model and identity profiles | `configOnly` for `IdentityBundleSpec` inputs | ProfileCompiler and Android framework/HAL integration; no stock property-spoof claim |
| GAID, App Set ID, GSF ID, SSAID and Play verdicts | `providerObservation` | Actual provider/caller context; absent providers report unavailable/unknown |
| User-authored input macro playback | `implemented` (read-only) | Record or write sequences in Macros and run them in a running device |
| Autonomous gameplay decision automation | `unavailable` | Gameplay decisions are not implemented |
| Memory writes, injection and FPS unlock | `unavailable` | No application path is exposed by this catalog |

`mutability` is independent from application capability. A setting may be
editable in the catalog while remaining `configOnly`; a `readOnly` descriptor
may still have `providerObservation` capability. The generic view should
disable editing when `editorEnabled` is false and should show the capability
and notes beside controls that need integration.

Font-scale migration is deliberate. Profiles written before the font-scale
field was added retain Android's effective default of `1.0`; the older
`ime_accessibility.font_scale` catalog value is not copied into the profile
because it was `configOnly` and had no Android application path. New values
are written and read back explicitly for Android user `0` during startup.

## Display refresh rate

The dedicated Display panel saves a requested refresh rate for the next device
start. At launch, MeoMeoPlayer limits that request to the lowest positive
maximum refresh rate reported by the connected macOS displays, with a 60 Hz
fallback when no usable limit is available. For example, a 120 Hz request with
a connected 60 Hz external display starts at 60 Hz. The saved request remains
120 Hz so a subsequent start can use it when the display configuration permits.

The effective launch value is supplied to the host engine's `-vsync-rate`, the
MMAP frame-request cadence, and Android's `peak_refresh_rate` preference.
Changing the saved value does not reconfigure an already running engine.
Reconnecting its display uses the active configuration and the current host
limit. Display hot-plug does not restart or reconfigure the Android engine.

These controls set the virtual display rate and the bridge's requested capture
cadence. The player's received-FPS counter measures frames delivered to the
Mac; it does not establish a game's rendering rate or unlock frame-rate modes
inside a third-party game.

The memory path is deliberately narrow: one fenced, read-only request is
limited to 1 MiB and is rejected when the process start time, maps generation,
session epoch, guest boot ID, or readable mapping no longer matches. This is a
diagnostic boundary for the current runtime, not a process-write or injection
interface.

`architecture/` is the design contract and system map. It describes planned
structures, dependencies, lifecycle records, and acceptance criteria; it is
not evidence that every structure is already wired into `Sources/`. Runtime
behavior and verification status come from the source implementation and
artifacts such as `output/runtime-smoke/report.json`.

There is currently no Play Integrity proof in this repository and no verified
Liên Quân Mobile session. A runtime smoke artifact is evidence only for the
exact guest/backend named by that run; an older SDK or debug-image report does
not establish managed-package root, a Google verdict, a game-server acceptance
result, or production-device parity.
