# GPU0039 integrated stability runtime verdict

**Verdict:** `incomplete` — the guest workload gate passed, while the host visible presentation gate remained incomplete.

This receipt covers the parent-owned final b629 guest with the GPU0039 ANGLE Metal package and Host GPU enabled. It records actual runtime evidence from the eight-run stability workload, the separate host observer, the content-provider reader, the failed preflight and reader attempts, and the post-960 native strict-eight diagnostic. The machine-readable record with exact paths and SHA-256 values is [new0039-angle-metal-lifecycle-refresh-integrated-stability-runtime-verdict.json](/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/Android16Expressive/20261021/source-recovery-20261022/NativeRuntime/AndroidEngine/patches/new0039-angle-metal-lifecycle-refresh-integrated-stability-runtime-verdict.json).

## What passed

The long guest workload completed all eight asynchronous 120-second runs for 960 measured seconds, with five-second warmups excluded. All complete runs kept the same engine/session identity and reported ANGLE Metal on Apple M3 Pro with zero GL errors. The recorded draw-submission rates were:

`59.933, 237.858, 237.658, 234.883, 237.542, 238.367, 238.117, 237.825 draw submissions/second`

Those numbers describe Android GL callback/submission throughput. They do not establish presented frames, in-game FPS, physical scanout, or a 240 FPS user-visible result.

The content-provider path also passed. Its preflight reported an adbd UID of 2000, a capable provider row for `dev.meomeoplayer.performanceprobe`, and the `meomeoplayer.performance-probe-provider.v1` schema. The provider smoke run completed and its result and samples were read from the provider. The first early result read was recorded as “result file is not available”; subsequent reads completed, so that readiness race is preserved as evidence rather than treated as a hidden success.

The separate post-960 native host-GPU strict-eight diagnostic completed 8/8 cases with zero failures, zero disabled cases and zero errors. That is a native diagnostic pass for the parent runtime and does not close the visible-window gate.

## What remains incomplete

The host observer recorded 1,111 samples over about 1,120.619 seconds. Every row reported `presentationVisibility=occluded` and `windowOcclusionVisible=false`; no row reported visible presentation and the presented counter remained zero. The analyzer therefore reports a longest visible active sequence of `0.000` seconds against the required `900.000` seconds. The observer also recorded `cpuPixelBytesCopied=0` and IOSurface upload mode, but those facts do not prove that the macOS window was visibly presented.

Two earlier attempts remain distinct:

1. The first long-workload invocation stopped during preflight because the runner searched only the canonical instance directory. It executed no workload. The checkpoint and the subsequent explicit disposable-fixture bundle support are retained as provenance; this receipt does not invent a raw first-attempt log.
2. The metrics-enabled v5 retry selected `run-as` against a deliberately non-debuggable APK. The production adbd UID 2000 could not use it, the reader reported “package not debuggable,” and the runner hit its poll deadline. The recorded result is an incomplete measurement-reader failure, not a GPU failure.

The complete hashes and evidence paths are in the JSON receipt. This work did not perform a production install or rollout and did not add software rendering. GPU0040's separate direct-blit/attachment follow-up is outside this GPU0039 verdict.
