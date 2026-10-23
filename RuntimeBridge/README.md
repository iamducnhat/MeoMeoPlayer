# MeoMeoPlayer RuntimeBridge

RuntimeBridge connects the Android Emulator gRPC controller to the native
macOS display and input boundary. The pinned AOSP `EmulatorController` proto
lives in `proto/`; generated bindings live in `generated/`; and
`runtime_bridge.py` is the process launched by the packaged app.

`RuntimeBridge/requirements.txt` is the development environment contract. It
contains `grpcio` and `grpcio-tools` for the local bootstrap environment and
stub generation. `RuntimeBridge/runtime-requirements.txt` is the separate
runtime contract for the relocatable standalone Python bundle. It contains
only `grpcio` and `protobuf`, and is tracked outside the ignored
`RuntimeBridge/python/` payload.

For development and protobuf generation, run:

```sh
RuntimeBridge/bootstrap.sh
```

This creates `.runtime-venv` and does not modify the host Python installation.
To provision the relocatable macOS arm64 Python 3.13 runtime, run:

```sh
Scripts/embed-python.sh
```

The provisioning script uses the local bootstrap environment and uv to obtain
the python-build-standalone distribution, installs the pinned runtime
requirements from `RuntimeBridge/runtime-requirements.txt`, and copies that
file into the generated `RuntimeBridge/python/` tree as provenance. The
standalone runtime and bootstrap environment are local build inputs; they are
not source files required in a clean checkout until provisioned.

Before app assembly, `Scripts/build-app.sh` validates the bridge source,
standalone interpreter, gRPC/protobuf imports, and generated service descriptor.
The default build stops before Swift compilation when the source exists but
the self-contained runtime is incomplete. The explicit diagnostic option
keeps a marked incomplete artifact for investigation and does not make it
installable:

```sh
Scripts/build-app.sh
Scripts/build-app.sh --diagnostic-incomplete-runtime
```

The reusable validator can be run directly against source or an assembled
bundle. The source path must be absolute:

```sh
python3 Scripts/validate-runtime-bridge.py \
  --source "$(pwd)/RuntimeBridge" \
  --json-out /tmp/meomeo-runtime-source-validation.json

python3 Scripts/validate-runtime-bridge.py \
  --app "$HOME/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app" \
  --require-installable
```

`Scripts/install-development-app.sh` runs the app validator on the source
bundle and again on its staged copy before swapping the installed app. A
diagnostic or incomplete receipt is rejected by that install gate.

`runtime_bridge.py` accepts `--grpc-port`, an optional `--token-file`, and a
session UUID. The token argument can be a raw token, a discovery INI
containing `grpc.token` and `grpc.port`, or the private directory containing
`pid_<pid>_info.ini` files. When a directory is supplied, the requested gRPC
port is matched before a token is selected and the bridge waits for the
per-process file to appear. This is important when several emulator instances
run at once.

The process stdout protocol is `orbit-frame-v1`:

```text
uint32 big-endian JSON-header-length | JSON-header | payload bytes
```

Frame payloads are RGBA8888, top-to-bottom. On the tested Android Emulator
36.3.10 gfxstream backend the incoming bytes are already top-down, so the
bridge preserves row order. Older providers can explicitly select
`--source-row-order bottom_up`; the old proto comment alone is not sufficient
to choose an orientation. `status` and `error` messages have no payload.
Swift sends newline-delimited JSON commands on stdin (`touch`, `key`, `text`,
`clipboard`, and `stop`), each carrying the active session UUID. Commands for
another session are rejected.

The bridge uses current emulator token metadata (`authorization: Bearer
<grpc.token>`) and does not print the token. The exact proto provenance and
SHA-256 are recorded in `PROTO_SOURCE.json`.
