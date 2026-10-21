# new0013 IOSurface transport v3

V3 is the full-chain hardening delta after the private probe found a lease-poisoning race. It is applied after `new0011-iosurface-transport.patch` and `new0012-iosurface-transport-v2.patch`.

- Patch SHA-256: `d0707a2e94aaea5dd48a895ac3fe617b681418455d726e440c8a02400eaa1825`
- Affected v3 files: `3`
- Provenance: `new0013-iosurface-transport-v3.provenance.json`
- Build receipt: `new0013-iosurface-transport-v3-build-receipt.json`
- Source freeze: `new0013-iosurface-transport-v3-source-freeze.json`

## Fixes

`mm_surface_server_reply` clears the request event after consuming its reply right. V3 snapshots the entire peer/session/request identity before the call, so a successful frame lease retains nonzero identity and ACK/ABANDON can release the correct slot.

The engine also stores the complete Mach audit token and scans at most once per second. It reclaims a leased slot only when `mm_surface_peer_is_dead` proves the exact token has disappeared with `ESRCH`. A producing or fenced slot is marked abandoned and held until GPU fence completion.

## Verification

The frozen IPC v2 header/C are byte-identical to the project API (`3f3fb5dc...` and `9e7240c3...`). The v3 patch applies cleanly to the reconstructed new0012 candidate and produces byte-identical current source. The arm64 SDK 26.5 backend build passed with exit status 0; the binary was not installed or launched by this subtask.
