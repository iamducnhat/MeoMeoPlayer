# Repository contribution guidance

## Read before host UI work

Before changing any macOS host UI, read
[`Documentation/macOS-27-UI-Guidelines.md`](Documentation/macOS-27-UI-Guidelines.md)
completely. The guide is the binding design and implementation contract for
the SwiftUI host surface. It records the Apple guidance, the user's binding
choices, and the project's engineering decisions separately; do not treat a
proposal or an inference as an existing runtime fact.

This repository targets macOS 27.0 or newer and the macOS 27 SDK. Do not add a
compatibility branch for an older macOS deployment target. Do not describe an
API as new to macOS 27 unless the Apple documentation or the local SDK marks
it as introduced in macOS 27. An API that was introduced earlier but is
available under the repository's minimum target is simply an available native
API.

## Scope and implementation rules

- Use documented SwiftUI and AppKit behavior for the purpose at hand. Prefer
  `NavigationSplitView` for sidebar navigation, `Settings` plus a grouped
  `Form` for app settings, native `Button` and `Menu` controls, native
  sheets/alerts/file importers, commands, focus, and keyboard shortcuts.
- Keep toolbars in SwiftUI with `ToolbarItem`, `ToolbarItemGroup`, and
  `ToolbarSpacer` where a spacer is needed. Let the system manage toolbar
  overflow. Do not invent a second toolbar or navigation chrome with custom
  capsules, tracking areas, hand-drawn button controls, or a custom
  `ButtonStyle` for ordinary host controls.
- Keep the host control plane and the Android guest presentation separate.
  `GuestTools/MeoMeoHome` owns the guest launcher rules (five columns and the
  Home-only dock); those Java/Android surfaces are not macOS SwiftUI views and
  are outside this host policy.
- The AppKit bridge is reserved for the Android Metal display/input surface
  and necessary system integration or file-dialog work. It must not recreate
  normal macOS buttons, menus, settings panes, navigation, or toolbar items.
- The root app manager and each per-instance app remain separate roles with
  separate UUID and bundle-identity boundaries. Do not collapse them while
  editing an unrelated UI surface.
- The existing icon decision is intentional: use the official bold Phosphor
  outline assets and preserve their existing filled variants unchanged;
  do not substitute SF Symbols without an explicit design decision. The
  host's Back, Home, and Recent actions use the bold `caret-left`, `house`,
  and `stack` assets respectively. The app/Dock icons use the user's supplied
  Icon Composer sources: `Packaging/Icons/Player.icon` for the manager and
  `Packaging/Icons/Device.icon` for each instance. Preserve the authored layers
  and appearance variants; compile them with the macOS 27 toolchain.
- Preserve the Permissions surface and its recovery links. It may open the
  relevant System Settings privacy pane or Login Items pane and show the
  documented path when a deep link is unavailable, but it must not claim to
  grant access, enumerate decisions macOS does not expose, or treat a guest
  `/proc` denial as a host privacy permission.

## Verification required for UI changes

Before and after a host UI change, capture actual screenshots of the affected
surface. Include the normal state, at least one failure or empty state, and a
keyboard-focus/keyboard-navigation state when the surface has controls. A
rendered mock, an off-screen preview, or a source inspection alone is not an
actual screenshot. Reacquire the current UI state after each dynamic
navigation or rerender before reporting a result.

Run the bounded static policy check from the repository root:

```sh
python3 Scripts/check-macos-ui-policy.py
```

The checker covers the macOS host files explicitly and excludes the Android
guest canvas. It is a guardrail, not proof of visual quality, accessibility
acceptance, runtime behavior, or Apple platform approval. Record those limits
and any unverified state in the handoff. Do not claim a future guarantee or
invent evidence that was not observed.

Avoid unrelated restyling. Preserve supplied layout, assets, semantics, and
behavior unless the request explicitly changes them. When a design choice is
unclear, use the purpose-to-API-to-source-to-verification matrix in the guide
and make the smallest change that satisfies it.
