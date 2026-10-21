# Rejected candidate: one-shot async native capture

Status: **REJECTED for implementation**.

The preserved one-shot candidate is stored in
`new0010-async-native-capture-rejected-one-shot.patch` together with its
original documentation and provenance record. It was rejected because it
submitted a PBO and immediately flushed and mapped it in the same screenshot
request, so it did not provide real frame-to-frame overlap. It also allocated
and deleted four full-size PBOs per request, reported a hard-coded zero
readback age, and acquired the FrameBuffer and capture locks in opposite
orders on different paths.

The replacement patch must use a persistent, demand-armed PBO sink with
truthful sequence/age diagnostics and the existing unary/MMAP copy/ACK path.
