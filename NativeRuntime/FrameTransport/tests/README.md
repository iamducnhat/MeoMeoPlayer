# IOSurface transport tests

`run-tests.sh` compiles the C transport directly against the macOS 27 SDK and
runs the protocol test as an independent native process. The test executable
then launches each client role with `fork` followed by `exec`, so the client
does not rely on inherited IOSurface framework state.

The test covers:

- an IOSurface Mach-port transfer across process boundaries;
- authenticated server request and client reply audit PID/euid checks;
- authenticated audit process-generation propagation and per-client session nonce/request ID;
- exact client-process death can be queried from the captured kernel audit token;
- slot, generation, and sequence preservation through ACK;
- explicit ABANDON handling for timeout/error paths, including a three-slot late-OK
  recovery pool, duplicate abandon, and a wrong-session nonce delivered to the
  lease layer for rejection;
- rejection of a reply from the wrong expected server PID;
- a per-request timeout followed by ABANDON before a late reply to the retired
  reply port;
- explicit v3 current-frame capability negotiation, including a timeout that
  abandons the exact reserved session/request identity;
- an unsupported capability response that does not reserve a normal frame;
- bounded rejection of an unknown extension opcode from an older peer;
- a current request proceeding while one normal request is blocked, while
  current requests remain serialized and a blocked normal request gets a
  retry turn that current requests cannot consume;
- a platform-independent capture admission policy check proving that one
  current request may preempt a normal reservation, then a normal retry gets
  one priority turn under a continuous current-request stream, while a
  monotonic 125 ms owner-bound retry lease prevents a paused/full-ring normal
  peer from starving current repaint forever;
- a capability probe that is already in flight when the service is unpublished,
  receiving `SERVICE_UNAVAILABLE` rather than a cached zero-feature result;
- ACK completing while another thread is blocked in a request receive, plus
  client destruction waiting for that request's timeout/ABANDON cleanup;
- client behavior after the server receive right is disconnected;
- cleanup of a malformed message's port descriptor without releasing the
  server's destination receive right.

The direct transport process test does not stand in for the gfxstream render
worker: the nonblocking RenderWindow queues, dispatcher shutdown gate, EGL
fence quarantine, and post-dispatcher service publication require the external
engine translation-unit/build and a disposable runtime. Those lifecycle
claims remain explicitly unverified until that candidate is built.

The reverse-fairness policy test is compiled separately because it has no Mach
or IOSurface dependency:

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
  xcrun clang++ -std=c++17 -Wall -Wextra -Werror -mmacosx-version-min=27.0 \
  -I /absolute/path/to/AndroidEngine/source/hardware/google/gfxstream/host \
  NativeRuntime/FrameTransport/tests/MeoMeoCurrentRequestFairnessTests.cpp \
  -o /tmp/MeoMeoCurrentRequestFairnessTests && \
  /tmp/MeoMeoCurrentRequestFairnessTests
```

The test source is excluded from the `CMeoMeoSurfaceTransport` SwiftPM target;
the script is the durable direct-Clang entry point.
