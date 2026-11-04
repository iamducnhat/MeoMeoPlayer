# Guest gfxstream compatibility probe

This directory carries the Android-side companion to the host gfxstream
ColorBuffer lifetime repair. The patch is a small compatibility change for
the existing render-control protocol: each affected guest producer sends the
existing synchronous `rcGetRendererVersion` readback immediately after
`rcBindTexture`. That closes the ordering gap observed when the RefCountPipe
retires a pbuffer or native image while the numeric bind is still queued.

The source baseline, patch chain, hashes, rebase rule, probe modes and Linux
builder evidence contract are machine-readable in
[`colorbuffer-bind-sync-manifest.json`](colorbuffer-bind-sync-manifest.json).
The patch itself is
[`../patches/new0009-colorbuffer-bind-sync-compatibility.patch`](../patches/new0009-colorbuffer-bind-sync-compatibility.patch).
It must be applied to the actual `hardware/google/gfxstream` checkout only
after the builder records its revision. Android 16 r4 is the pinned reference
baseline; a different gfxstream revision requires a reviewed equivalent delta
and a fresh hash.

## Private probe build and run

The probe is deliberately an opt-in Soong `cc_binary`. It is not in
`PRODUCT_PACKAGES`, so it does not add bytes to the production guest image.
On the Linux/AOSP builder:

```sh
m meomeo_colorbuffer_bind_sync_stress
adb push out/target/product/<device>/system/bin/meomeo_colorbuffer_bind_sync_stress /data/local/tmp/
adb shell chmod 755 /data/local/tmp/meomeo_colorbuffer_bind_sync_stress
adb shell /data/local/tmp/meomeo_colorbuffer_bind_sync_stress --mode=both --iterations=100
adb shell /data/local/tmp/meomeo_colorbuffer_bind_sync_stress --mode=both --iterations=3 --retirement-delay-ms=8000
adb shell /data/local/tmp/meomeo_colorbuffer_bind_sync_stress --mode=legacy-negative --iterations=20
adb shell rm /data/local/tmp/meomeo_colorbuffer_bind_sync_stress
```

The exact output path can differ for a private `m <module>` build; use the
path emitted by Soong rather than assuming an installed product path. The
pbuffer mode renders a texture-capable producer pbuffer, moves the context to
a separate render pbuffer before calling `eglBindTexImage`, then destroys the
producer immediately after the bind. There is deliberately no GL query,
readback, context transition, or `eglReleaseTexImage` call in that interval:
each can flush the render-control stream and make an unfenced guest look
healthy. The probe performs its first `glFinish`, error query, and readback only
after the producer close. `--retirement-delay-ms=0..30000` optionally waits
after the close so a Linux worker can amplify background ColorBuffer retirement;
it is a test delay and does not retain resources or repair the runtime. The
ordering is required by EGL and keeps the probe focused on the ColorBuffer
lifetime window instead of testing the invalid-current-surface `EGL_BAD_ACCESS`
case. The probe reports every API and GL result per iteration. It fails when a
required native-buffer extension is unavailable or an iteration fails; it never
turns a missing extension or an unexecuted loop into a pass. The
`legacy-negative` mode is an intentional invalid-EGL API control. It verifies
that stale/no-surface calls are rejected and does not claim that the old
unfenced race is safe. Native-buffer iterations also verify the returned
`AHardwareBuffer_Desc` before creating the EGL image, then destroy the EGL image
and release the buffer before the optional retirement delay and post-close GL
check.

This repository does not run the probe on macOS and does not include it in the
guest product. A real result requires a Linux/AOSP build, the matching
hardware Metal host backend, a booted guest and captured ADB logs.
