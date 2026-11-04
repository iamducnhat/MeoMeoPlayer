# Netsim callback lifetime fix

This directory records the source patch and the binary review contract for the
native Android Engine shutdown fix. The failure was a `std::bad_function_call`
from the gRPC callback tag during netsim stream teardown. The fix has two
parts:

* `CallbackWithStatusTag` and `CallbackWithSuccessTag` test their captured
  `std::function` in both `GRPC_ALLOW_EXCEPTIONS` branches.
* `PacketStreamerTransport::OnDone` tests `mChannelFactory` before invoking it
  and follows the existing null-channel reconnect failure path when the
  factory is absent.

The combined review patch is `0001-netsim-callback-lifetime-null-function.patch`.
The Android Engine build applies the two project-local copies in
`NativeRuntime/AndroidEngine/patches/`: one to the `external/grpc` project and
one to the `external/qemu` project. Keeping the project-local copies avoids
applying a multi-project patch from the wrong Git worktree.

The baseline is pinned to the source blobs below. The build refuses to apply
the fix when either blob is unknown; a patch that happens to apply to a changed
source tree is not accepted as proof of the same fix.

| project | file | baseline commit | baseline blob |
| --- | --- | --- | --- |
| `external/grpc` | `include/grpcpp/support/callback_common.h` | `fea7de5acfa2da17203f8eea78f974b41bcb6807` | `6227e7942507fa4838b499ded55045e4378872b0` |
| `external/qemu` | `android-qemu2-glue/netsim/PacketStreamTransport.cpp` | `f0c183f1cc7456ecd6f3607f2f47893768ae4334` | `b1bda8b22c1a2319ab3427728f0135640df27c48` |
| `external/qemu` | `android-qemu2-glue/netsim/qemu-packet-stream-agent-impl.cpp` | `f0c183f1cc7456ecd6f3607f2f47893768ae4334` | `11e9263a7b437c9612a62ffbb3c0f890ee0492fd` |

`Scripts/build-android-engine.sh` applies these patches idempotently. It
accepts an already-applied patch only when reverse `git apply --check` succeeds,
and records the patch hashes and baseline checks in source provenance. When an
existing build tree is reused, the workflow queries Ninja's complete
dependency database with the read-only `ninja -t deps` tool and invalidates
every target that includes `callback_common.h`. It resolves targets through
compiler `.d`/`.daux` files or the target path, and stops if Ninja reports a
consumer whose object cannot be resolved. Only a tree without `.ninja_deps`
uses the depfile-only fallback. The marker fingerprints `.ninja_deps` and all
build archives, and is refreshed after a successful build, so a changed
dependency database or archive cannot be hidden by a patch/source-only skip.
This prevents a stale weak ODR instantiation in a static archive from
surviving an incremental build; the workflow does not maintain a handwritten
list of four generated translation units.

For a clean source checkout, the bounded preflight is:

```sh
SRC="$HOME/Library/Developer/MeoMeoPlayer/AndroidEngine/source"
git -C "$SRC/external/grpc" rev-parse HEAD:include/grpcpp/support/callback_common.h
git -C "$SRC/external/qemu" rev-parse HEAD:android-qemu2-glue/netsim/PacketStreamTransport.cpp
git -C "$SRC/external/grpc" apply --check \
  /absolute/path/to/NativeRuntime/AndroidEngine/patches/0004-grpc-callback-null-function.patch
git -C "$SRC/external/qemu" apply --check \
  /absolute/path/to/NativeRuntime/AndroidEngine/patches/0005-netsim-callback-null-factory.patch
```

The standalone `Scripts/build-native-qemu.sh` builds upstream QEMU 10.1.5,
which has neither the Android Engine gRPC project nor the netsim transport.
It must not silently consume this Android-specific patch. The Android Engine
workflow is the owner of this patch; the standalone workflow remains a
separate bare-QEMU build.

After a native Android Engine build, the final QEMU is reviewed with the link
map and disassembly gate recorded in `provenance.json`:

1. the selected `CallbackWithSuccessTag::Proceed` and `InvokeObject` symbols
   must come from the rebuilt generated gRPC object named by the link map;
2. the empty captured-target branch in `InvokeObject` must return normally;
3. the branch must not call `__throw_bad_function_call`.

The bounded read-only checker is:

```sh
python3 Scripts/verify-native-qemu-callback-fix.py \
  --qemu /absolute/path/to/qemu-system-aarch64-headless \
  --link-map /absolute/path/to/qemu-link-map.txt \
  --disassembly /absolute/path/to/disasm-invoke-object.txt \
  --output /absolute/path/to/binary-gate.json
```

The checker binds the link-map object index to both callback symbols, checks
the selected `InvokeObject` body for an empty-target branch and normal return,
and rejects a throw branch. It is evidence-only and does not start the
emulator.

This source record does not claim a guest boot, Play Integrity result, or a
clean runtime shutdown. Those are separate validation gates. The v2 QEMU
candidate and the old AA15/v1 artifacts remain outside this source patch
directory and are preserved independently.

## Candidate follow-up: `0006-netsim-callback-holds.patch`

`NativeRuntime/AndroidEngine/patches/0006-netsim-callback-holds.patch` is a
follow-up to `0005-netsim-callback-null-factory.patch`. Apply `0005` first;
the follow-up is generated against that already-patched QEMU tree and must not
be applied to a clean checkout as a replacement for the null-factory patch.

The source evidence for this candidate is the 2026-10-18 QEMU crash report:
the event-engine worker was finalizing a client write operation in
`RunClientInterceptors`, while another thread was destroying the same
`ClientContext` from `PacketStreamerTransport::OnDone`. The candidate repairs
the lifetime contract at the netsim boundary:

* `SimpleAsyncGrpc.h` stops the queue writer after a failed write and drops
  queued tail messages during cancellation, so a failed callback cannot start
  another write during reactor teardown.
* `PacketStreamTransport` and the netsim Wi-Fi transport add holds before
  `StartCall`, gate operations initiated from QEMU or the forwarding API, and
  release those holds only after the external callers have drained. Startup
  cancellation is deferred until `StartCall` and `StartRead` have installed
  the holds. Wi-Fi `OnDone` signals the reader instead of joining a thread from
  a gRPC reaction.
* The QEMU chardev no longer embeds a placement-new weak pointer. An
  independently owned, mutex-protected connection state publishes each
  transport before its callback reactor starts, holds a QEMU Object reference
  for detached connect work, and snapshots an Object reference for
  `qemu_chr_be_write` without retaining a lifecycle mutex across the QEMU
  frontend callback. Wi-Fi uses synchronized `shared_ptr` snapshots and
  keeps the callback/reader lifetime independent from the static owner; a
  self-thread teardown detaches the thread so its destructor cannot terminate
  on a joinable `std::thread`.

The candidate does not disable netsim, change renderer selection, suppress
crash logs, or add a timeout as a lifetime workaround. It remains candidate
only until the coordinated Android Engine build and a longer native GPU
runtime soak complete.

The bounded source checks are:

```sh
output/native-netsim-lifetime/simple-async-grpc-queue-writer-test
git -C "$HOME/Library/Developer/MeoMeoPlayer/AndroidEngine/source/external/qemu" diff --check
```

The queue-writer test covers failed-write closure, successful queue draining,
cancellation with an in-flight item, and a blocked `StartWrite` interleaved
with `CloseWrites`. The three netsim translation units
(`PacketStreamTransport.cpp`, `NetsimWifiForwarder.cpp`, and
`qemu-packet-stream-agent-impl.cpp`) also compile against the Android Engine
target rules. These checks do not prove a live netsim reconnect, a full
emulator boot, or a clean long-running GPU session.
