# MeoMeoUI guest foundation

This directory contains the small dependency-light UI foundation shared by
native MeoMeo guest applications. Each APK compiles the source into its own
package; there is no runtime service and no AndroidX dependency.

`MeoMeoContinuousCornerDrawable` is the shared XML-inflatable and programmatic
surface drawable. It delegates every path to `MeoMeoCornerGeometry`, whose
`CONTINUOUS_SMOOTHING = 0.60f` is an explicit smoothing parameter rather than
a percentage radius. The geometry uses a straight-to-cubic, measured circular
arc, and cubic-to-straight segment construction with edge-budget normalization.
The default policy reduces effective smoothing when a measured compact surface
cannot fit the requested extent; the radius remains explicit.

`MeoMeoDesignTokens` owns the shared dp rhythm and semantic surface choices.
`MeoMeoDensity`, `MeoMeoMotion`, and `MeoMeoIconMetrics` keep density, system
motion scale, touch targets, and Phosphor optical metrics consistent. Existing
compact/regular token method names remain source-compatible with RootManager.

The native build scripts include this source directory explicitly. A missing
foundation is a build error; an APK must never silently fall back to a local
shape implementation. Home and Root remain separate consumers and retain
ownership of their lifecycle, role identity, signing, and runtime QA.
