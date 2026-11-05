# Host library design

## Reference and scope

The owner selected Sketch as the primary visual reference on 5 November 2026.
PlayCover, VirtualBuddy and Apple's Landmarks sample are not the visual target
for this iteration. The [macOS 27 UI guidelines](macOS-27-UI-Guidelines.md)
still govern the host.

The reference was inspected in the installed Sketch 2026.2.1 Mac app: the
loaded Recents browser and an empty document with its sidebar, toolbar and
Inspector. The browser's initial loading placeholders were not treated as
finished content. Local captures are retained with the QA record, outside the
source tree. These observations describe Sketch, not completed MeoMeoPlayer
behavior.

Sketch's [Copenhagen design tour](https://www.sketch.com/blog/a-tour-of-copenhagen/)
explains its subdued fixed sidebars, contextual toolbar and selective use of
glass. Its [toolbar documentation](https://www.sketch.com/docs/interface-and-settings/the-mac-app-interface/the-toolbar/)
describes actions that follow the current selection. Sketch also uses custom
controls; those are not implementation instructions for this SwiftUI host.

## Application to the emulator

The manager remains a library of Android instances. Each running instance
remains a separate player app with its own UUID and bundle identity. A device
is not a document, and the host does not acquire Sketch's drawing, account or
collaboration features.

The implementation should keep the content dominant and the chrome quiet:

- One title in the native window toolbar, with no repeated content heading or
  introductory dashboard copy.
- A concise sidebar for real collections and activity. Every collection must
  be backed by existing instance data.
- Grid and list presentations of the same devices, with persistent selection
  and the same commands. Use the supplied Device artwork as device artwork;
  do not imply it is a live guest screenshot.
- Start or Open acts on the selected instance. Rename, Clone, Favorites and
  Delete use native menus and native sheets or confirmations. Multiple
  selection retains the batch operations.
- Search, sorting and the presentation switch live in the native toolbar.
  Ordinary settings remain in grouped forms.
- Preserve semantic colors, the authored app icons and the registered bold
  Phosphor assets. Selection, keyboard focus and running state must remain
  distinguishable without relying on color alone.

## Purpose and API mapping

| Purpose | Native implementation | Verification |
| --- | --- | --- |
| Library navigation | `NavigationSplitView`, sidebar `List` | Visible destination, keyboard navigation, hide/show and resize |
| List presentation | `List(selection:)` | Single and multiple selection, row actions and double-click |
| Grid presentation | SwiftUI layout, native `Button` and `Menu`, SwiftUI focus and key handling | Pointer and keyboard selection, command context, narrow window |
| View and collection choices | Native `Picker`, `Menu`, toolbar items | Persistence, search/filter interaction and toolbar overflow |
| Clone and rename | Grouped `Form` in a native sheet | Default/cancel actions, empty/error feedback and focus return |
| Delete/reset | State-bound SwiftUI alert | Cancel preserves data, stopped/running guards and correct target |

Implement this layout with SwiftUI and the native toolbar. Do not add a second
toolbar, custom styles for ordinary buttons or a replacement sidebar. The
display and input bridge are outside this library work.

## Acceptance record

On 6 November 2026, release candidate 2026110601 was inspected in the running
Mac app using an isolated six-device library. The retained captures cover the
grid, native list, search-empty state, native rename form with an empty name,
and a tiled minimum-width window. The unchanged rename form was exercised in
the earlier debug candidate; the final grid/focus fix was retested in the
release app. Native toolbar search collapsed to its search button at narrow
width and expanded into a focused field when used.

Actual grid actions verified pointer selection, Right Arrow, Shift-Arrow
range selection, Command-A and Space toggle. Focus and selection remained
distinct; toggling selection did not start a guest. A double-click in the
separate Google QA library launched its disposable instance. No production
catalog was changed for these checks.

The check was in the Mac's current dark appearance. Full VoiceOver and Full
Keyboard Access coverage, every window size, and a complete light-appearance
matrix remain untested. Static policy checks, compilation and offscreen
renders are separate evidence; none establishes visual quality or Apple
platform approval by itself.

The grid uses editing focus for selection, via `focusable(interactions: .edit)`
and `FocusState`. A pointer selection explicitly focuses its collection item
so arrow keys can move through devices. Ordinary native toolbar/menu buttons
retain their system behavior. Apple's [focus cookbook](https://developer.apple.com/videos/play/wwdc2023/10162/)
and [focusable documentation](https://developer.apple.com/documentation/swiftui/view/focusable(_:interactions:))
explain the difference between editing and button activation focus on macOS.
These APIs are available under the macOS 27 target; they were introduced
earlier. Real keyboard navigation is checked in the running app, separately
from compiled handlers or accessibility labels.
