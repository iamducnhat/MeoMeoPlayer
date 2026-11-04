# Android guest visual design

## Authority and implementation status

The user's 21 October 2026 direction expands the original Pixel Android 16
QPR1-only visual brief: research iOS 26 Liquid Glass, iOS 27 and current Huawei
interfaces, then redesign the Android guest coherently with Phosphor system
icons. These references inform one MeoMeo design system. They do not authorize
copying proprietary assets or replacing working Android components with demos.
The pinned Android 16 r4 platform, root broker, Play services integration and
Host GPU remain the engineering foundation. The separate macOS host continues
to follow `macOS-27-UI-Guidelines.md`.

This document distinguishes source findings from project decisions. Tokens
below are MeoMeo implementation choices, not measurements attributed to Apple
or Huawei. A source change or successful compilation is not rendered acceptance.

## Research findings

- [Apple HIG: Materials](https://developer.apple.com/design/human-interface-guidelines/materials)
  places Liquid Glass in the control/navigation layer, above content, and
  recommends restrained application. Content backgrounds use standard
  materials. This supports selective translucent chrome rather than glass
  behind every list row.
- [Meet Liquid Glass, WWDC25](https://developer.apple.com/videos/play/wwdc2025/219/)
  describes adaptive materials, concentric nested geometry and scroll-edge
  separation. Reduced transparency, increased contrast and reduced motion are
  part of the design. Reading its transcript is not visual playback validation.
- [Apple's iOS 27 overview](https://www.apple.com/os/ios/)
  emphasizes more uniform refraction, improved contrast and sharper icons.
  [Apple's update notes](https://support.apple.com/en-mide/149076)
  describe adjustable glass appearance. The applicable lesson is readable,
  controlled material strength; Android does not acquire Apple's renderer.
- [Huawei's current design overview](https://developer.huawei.com/consumer/cn/design)
  describes spatial materials with consistent optical and interaction behavior.
  Its [transition-motion guide](https://developer.huawei.com/consumer/en/doc/design-guides-V1/transition-motion-0000001158153645-V1)
  connects transitions to hierarchy and continuous movement between related
  elements. This informs spatial continuity, not copying a Huawei skin.
- The official [HarmonyOS 7 overview](https://consumer.huawei.com/cn/harmonyos-7/)
  also shows optical response to direct manipulation and spatial cards. Its
  particle and 3D demonstrations are reference material, not requirements to
  add continuous effects to this lightweight emulator. MeoMeo keeps feedback
  tied to a real user action and respects reduced effects.
- [Android cross-window blur APIs](https://developer.android.com/reference/android/view/WindowManager#addCrossWindowBlurEnabledListener(java.util.function.Consumer%3Cjava.lang.Boolean%3E))
  explicitly allow blur support to change at runtime. A supported blur path
  needs a readable nonblurred fallback. Blurring a view's own content is not
  equivalent to sampling content behind it.

## Shared product rules

| Purpose | MeoMeo decision | Implementation and acceptance |
| --- | --- | --- |
| Layout rhythm | 4dp base; 8/12/16/24dp spacing roles | Measured window bounds and insets; never stretch dp to fill pixels |
| Touch/focus | 48dp minimum control target; visible native focus/ripple | Keyboard, touch and accessibility action all reach the same real action |
| Text | Native Android font, `sp`, 14–16sp ordinary text with role-based titles | Allow nonlinear 200% font scaling, multiline labels and scrolling |
| App shape | One framework rounded rectangle, 22% corner radius | `config_icon_mask` supplies adaptive and legacy masks; no nested plate |
| System glyphs | Official Phosphor bold outline vectors, consistent optical size | Preserve license/provenance, tint and state semantics; no emoji substitutes |
| App identity | Installed third-party artwork stays intact | Play Store and games retain their actual package icons |
| Surface hierarchy | Wallpaper/content, readable tonal panels, floating utility chrome | Home dock/search may be translucent; long text and permission decisions need stable contrast |
| Geometry | 28dp main floating panels; capsule for compact search; nested radii respect inset | Do not round the rectangular physical guest screen or add fake hardware safe areas |
| Color | Shared Android dynamic tonal roles in light/dark | Accent signals action/state; it is not a fill for every container |
| Motion | Short continuous transformations with a clear origin and destination | Interruptible native animation, respect all disabled animation scales; no generic left slide |
| Effects | GPU-native bounded effects; no per-frame screenshot/readback/CPU blur | Measure frame timing and RAM; provide tonal fallback without changing Host GPU renderer |
| Accessibility | Contrast and reduced effects are functional states | Readable labels/actions with blur absent, large text, RTL and IME |

The launcher retains five columns where space permits and its dock appears
only on Home. At narrow logical widths or large text, measured reflow and
scrolling take precedence over overlap. Search remains functional and keyboard
accessible. Root consent must clearly identify the caller and the difference
between one-time and persistent permission.

## Ownership and boundaries

- Framework overlay owns adaptive mask, system geometry and task animations.
- Native AOSP SystemUI owns notifications, Quick Settings, media, volume,
  status, lock screen and power interactions. Replace product-controlled
  resource glyphs only after identifying their exact pinned-source consumer.
  Dynamic signal strength, charge, animation, privacy and third-party
  notification identities must not become static decorative icons.
- MeoMeoHome owns Home, dock, drawer, search and launcher interaction states.
- MeoMeo Root owns app search, grants, caller identity and consent presentation;
  the authenticated broker remains the authority for permission decisions.
- Android Settings remains largely intact. Shared tokens and specific
  inconsistencies can change; a wholesale reskin is outside the current need.

MeoMeo Root uses an adaptive compact layout when the available window height is
640dp or less. The status and UID policy surfaces collapse into the App access
header so the installed-app list remains visible in a medium-height landscape
window. Compact surfaces use a smaller 22dp radius and a 52dp native SearchView;
interactive controls keep the 48dp minimum. The regular-height layout keeps the
larger 28dp panels and its more generous spacing.

True Apple Liquid Glass includes proprietary optical rendering. A translucent
Android surface must be described by its actual implementation. Do not call a
solid gradient, foreground blur or static screenshot a real refractive material.
Likewise, an icon-bounded launch animation is not a complete privileged
icon-to-task return transition. Record the implementation's actual limits.

## Acceptance

Capture before/after rendered Home, search (results and empty), Root, consent,
QS and editing, notifications/media, volume, recents, lock/power and permission
surfaces. Use the supplied photograph and a high-contrast background in both
themes. Check DPI 72/160/240/320/480/640, font 1/1.3/2 with bounded pairwise
coverage, portrait/landscape, IME, keyboard focus, RTL and disabled animations.
Record the exact system/APK build and runtime epoch for each observation.

Measure active interaction separately from a static screen, hidden/occluded
windows and idle zero-FPS reporting. Compare frame timing, GPU errors and
memory before/after on Host GPU. A static screenshot cannot establish animation
quality, 240 FPS support or prolonged stability. Finish with root, Play Store,
navigation and application-launch checks on the same booted image.
