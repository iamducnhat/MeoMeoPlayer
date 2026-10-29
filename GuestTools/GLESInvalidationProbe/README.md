# GLES invalidation probe

This permission-free, offline QA APK isolates a resident Android process
crash around GLES3 framebuffer invalidation. It creates one ES 3 EGL pbuffer
context, calls the platform `GLES30` APIs with `count=0` and an empty
attachment array on the default framebuffer and a complete user FBO, then
checks the expected `GL_INVALID_VALUE` response for negative counts. Positive
existing-FBO calls must leave the context error-free.

It also checks invalid-target (`GL_INVALID_ENUM`) and negative-width
sub-framebuffer cases (`GL_INVALID_VALUE`) with zero attachments on both FBO
types. The extension probe uses `GL_FRAMEBUFFER`, as required by
`GL_EXT_discard_framebuffer`.

The zero-count calls are not short-circuited in Java; they are direct platform
JNI calls. If the runtime exposes a Java `glDiscardFramebufferEXT` binding and
advertises `GL_EXT_discard_framebuffer`, the probe also calls that binding with
`count=0`. Otherwise the result records a skipped case and why.

The result is written to the probe's private file:

`/data/user/0/dev.meomeoplayer.glesinvalidationprobe/files/gles-invalidation-result.json`

`build.sh` performs no install, launch, ADB operation, network access, root
operation, or access to another application's data. The APK is signed with a
temporary debug key and verified by `apksigner`; a separate QA runner may
install/launch it when the active guest is ready.
