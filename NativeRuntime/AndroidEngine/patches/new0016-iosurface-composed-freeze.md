# MeoMeoPlayer IOSurface composed freeze — new0016 IPC lifetime gate

Generated: 2026-10-20T09:13:11.708655+00:00

This refresh keeps the accepted Host GPU IOSurface producer and adds the repaired
transport client concurrency contract from `NativeRuntime/FrameTransport`.

- Engine C: `efc37d654a95eb1d6d860703370c77a0ca7293ec32e3bf6b3b519410d6afeee5`
- Engine header: `d98ddb91d67b01ea7d24baa53af3598c024fcd4223c6dab03ac10696f318793b`
- FrameTransport tests: PASS
- Backend: `5b330f0b17bdcc0b1043f3d5ada5ad3975fd13198603be212d7f1927acb8a8bc`
- Static archive: `e2edc7b107422c7b43dff55550a1c3b00380a0c350e12f577b6132efd2bc2bf2`
- Build log: `c4de9e1f5b69beff0ec8ece40ff59507a9eec75b6589914d24d4681df4591f5d`
- Ordered composed patch: `d986e3542f643bd332be68f211e5fd01b8b00c6cb8d73d818a646b08bd753edc`
- Full source freeze: `dbcfbcb98b053ef789261f239c02b8dcd2bf290752019a25183d65782dd2037f`
- Strict v3 source freeze: `d18af4cc8b61d238b960e01fa7e06d6f3fe6936fcdd256b12098640d79cc63b5`
- Strict v3 build receipt: `e1cb8aaf4a474c01579230394c0ba04c58a37ac4096a39ad4744aed0b78544f7`
- Strict v3 provenance: `07c5dc4201e68e4af9bb34dca4995af842f9cc93872d9da8a57a5fcbd33824a4`

The new C API repair uses a request mutex for request/abandon-ledger
serialization and a separate short lifetime gate. ACK and explicit ABANDON are
allowed to complete while a request is waiting for its bounded reply. Destroy
marks the client closed, waits for active calls, then releases Mach rights and
memory. It does not alter the public message layout or protocol identity.

The display path remains Host GPU with one ColorBuffer-to-IOSurface GPU blit;
there is no `glReadPixels`, PBO, CPU staging buffer, `IOSurfaceLock`, or software
fallback. Runtime pixel and held-lease acceptance remains the parent H7 gate;
this engine refresh does not claim formal 240 FPS performance.

Strict staging still requires the packager to resolve the preserved predecessor
receipt's historical `frame_buffer.cpp.o` mismatch before package validation.
The refreshed v2 receipt binds the ten current v2 translation units. The preserved
new0011 predecessor still owns the legacy `frame_buffer.cpp.o` evidence; its old
object digest remains a separate packager blocker and is not rewritten here.
