# new0020: preserve `RenderTargetMtl::mFormat` during move

`RenderTargetMtl` owns the Metal texture handle and a non-owning pointer to the
ANGLE format metadata used by the render-target path. Its move constructor
moved the texture fields but omitted `mFormat`. A moved render target therefore
still looked drawable while `getFormat()` returned null. The same loss occurred
when a `std::vector<RenderTargetMtl>` relocated its elements.

This candidate adds the missing `mFormat(other.mFormat)` initializer. It is a
single owner-side fix and is intended to apply after
`new0019-metal-read-target-refresh.patch`; the existing 0019 read-target guard
is preserved byte-for-byte in the candidate source.

The isolated native regression uses an actual Metal device and a real
`MTLTexture` on the Apple Silicon host. Against the 0019 preimage it reports
`moved_format=0`, `vector_relocated_format=0`, and exits 1. Against this
candidate it reports both values as 1 and exits 0. This is a source-level
correctness check for the ANGLE class; it is not a guest launch or a Host-GPU
soak result.

The candidate build produces an arm64 macOS 27 `libGLESv2.dylib` in an
isolated directory using the pinned 0019 GN/Ninja dependency graph and the same
Xcode clang wrapper. It is ad-hoc signed only for local artifact validation.
The artifact was subsequently loaded only by a separate candidate QA fixture;
it was not installed into the canonical engine or `/Applications`, and the
canonical engine was not changed. No software-rendering fallback is
introduced.

## Isolated runtime QA result

The candidate library was loaded by the isolated 0020 fixture at
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/angle0020-gpu-qa-20261022/Systems/MeoMeoAndroid.meomeosystem/emulator/lib64/gles_angle/libGLESv2.dylib`.
The loaded-file SHA-256 is
`726a182d128b43bf1ac86e69e44e68ab6cdcbdd9722f3b16398338b8340849be`, as
recorded in `loaded-host-libraries.json`. The runtime stayed on the hardware
ANGLE Metal path (`Apple M3 Pro`); this is a candidate QA run, not an
installation of the canonical engine.

The 22 October Quick Settings check exposed a separate unresolved issue. The
SystemUI hierarchy and window dump reported an expanded, visible
`NotificationShade`/Quick Settings surface, but both the native IOSurface
capture and the ADB screenshot remained the Android home screen, differing from
the home baseline only in the status-bar band. The native receipt was
successful at sequence 271 (1600×900), while `expand-settings.txt` was empty
and `blur-setting.txt` contained `null`. The captured pixels therefore do not
constitute a valid blur regression: they show a frame/state synchronization
mismatch before any blur pixels can be judged.

This runtime observation does **not** show that preserving `mFormat` repaired
normal Quick Settings blur, and it does not identify a new ANGLE blit defect.
The next test must gate the pixel capture on a post-trigger compositor frame in
which `NotificationShade` is active and the frame differs from the home baseline
outside the status bar. Until that gate passes, the normal-blur issue remains
`root_cause=unproven`; blur must stay enabled and the host must stay on the
hardware GPU path.

The pinned AOSP composition code gives a concrete second gate for that test.
`CompositionEngine::Output::updateCompositionState()` forces client composition
when a visible layer requests background blur, and
`Display::applyCompositionStrategy()` then reports `usesClientComposition=true`
for that frame. `RenderSurface::prepareFrame()` maps that state to GPU or mixed
composition, after which `RenderSurface::queueBuffer()` publishes the client
target. The only available SurfaceFlinger dump in this QA directory predates the
Quick Settings action and reports `usesDeviceComposition=true`,
`usesClientComposition=false`, with only the home layer and status bar as HWC
device layers. It therefore cannot test the client-target path. A post-trigger
dump must record the display composition state, the active `NotificationShade`
layer, client-target/frame-counter progress, and the new native pixels together.
Only if those facts are present and blur is still absent should the next narrow
diagnostic inspect client-target rendering or the Skia blur output; changing HWC
composition or disabling overlays is not justified by the current stale-frame
evidence.

## Candidate evidence

- Candidate root: `/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0020-metal-render-target-move-format-20261022`
- Staged arm64 artifact: `build/angle/libGLESv2.dylib`, SHA-256 `726a182d128b43bf1ac86e69e44e68ab6cdcbdd9722f3b16398338b8340849be`
- Build output: `source/build/angle-deps-root/angle/out/arm64-metal/libGLESv2.dylib`, SHA-256 `76f6099ce1887a8c231e8251ae73b179815e63103959eda955de72a3fd1c18a9`
- `ninja -C .../out/arm64-metal -j4 libGLESv2`: exit 0; the isolated incremental rebuild took 3.021 seconds.
- ABI comparison against the staged 0019 library: 1,934 exports on each side, with zero missing and zero additional exports.
- Native regression: `diagnostics/render-target-move-regression`; base exit 1 with `moved_format=0` and `vector_relocated_format=0`; candidate exit 0 with both values 1 on an Apple M3 Pro Metal device.

The machine-readable receipt is
`build/new0020-angle-candidate-receipt.json`. The patch provenance file in the
repository records the source, artifact, signing, regression, and isolation
hashes. The regression is a direct class-level Metal test; it does not prove a
guest rendering fix or a 900-second Host-GPU soak. The separate runtime QA
observation above is recorded only as evidence that the candidate library was
loaded and that the normal-blur failure remains unresolved.
