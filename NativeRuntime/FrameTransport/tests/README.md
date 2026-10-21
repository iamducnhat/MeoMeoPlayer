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
- ACK completing while another thread is blocked in a request receive, plus
  client destruction waiting for that request's timeout/ABANDON cleanup;
- client behavior after the server receive right is disconnected;
- cleanup of a malformed message's port descriptor without releasing the
  server's destination receive right.

The test source is excluded from the `CMeoMeoSurfaceTransport` SwiftPM target;
the script is the durable direct-Clang entry point.
