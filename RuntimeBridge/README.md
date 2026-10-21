# Orbit RuntimeBridge

This directory contains the small process that connects a stock Android
Emulator gRPC controller to the native macOS display. It uses the pinned AOSP
`EmulatorController` proto in `proto/`, generated Python bindings in
`generated/`, and a project-local Python virtual environment.

Run `./bootstrap.sh` once from the checkout. It creates `.runtime-venv`,
installs only the two gRPC packages in `requirements.txt`, and regenerates the
bindings. No global Python packages are changed.

`runtime_bridge.py` accepts `--grpc-port`, an optional `--token-file`, and a
session UUID. The token argument can be a raw token, a discovery INI containing
`grpc.token` and `grpc.port`, or the private directory containing
`pid_<pid>_info.ini` files. When a directory is supplied, the requested gRPC
port is matched before a token is selected and the bridge waits for the
per-process file to appear. This is important when several emulator instances
run at once.

The process stdout protocol is `orbit-frame-v1`:

```text
uint32 big-endian JSON-header-length | JSON-header | payload bytes
```

`frame` payloads are RGBA8888, top-to-bottom. On the tested Android Emulator
36.3.10 gfxstream backend the incoming bytes are already top-down (verified
against the guest PNG capture), so the bridge preserves row order. Older
providers can explicitly select `--source-row-order bottom_up`; the old proto
comment alone is not sufficient to choose an orientation. `status` and `error` messages have no payload. Swift sends
newline-delimited JSON commands on stdin (`touch`, `key`, `text`, `clipboard`,
and `stop`), each carrying the active session UUID. Commands for another
session are rejected.

The bridge uses current emulator token metadata (`authorization: Bearer
<grpc.token>`) and does not print the token. The exact proto provenance and
SHA-256 are recorded in `PROTO_SOURCE.json`.
