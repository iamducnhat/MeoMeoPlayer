# Contributing

MeoMeoPlayer is a free Android emulator project for Apple Silicon Macs. The
original project source code covered by the root MIT license may be used and
modified under those terms. The GitHub repository is currently private, so
public access to the source has not been enabled.

## Before making a change

- Read the relevant module documentation and keep changes within that
  module's responsibilities.
- Preserve existing file-level SPDX identifiers and third-party notices.
- Do not add Google packages, signed Android images, user data, signing keys,
  credentials, raw MuMu inspection data, or local build and QA records.
- Add the appropriate `SPDX-License-Identifier: MIT` header to new original
  source files. Keep upstream-derived files under their upstream terms and
  preserve their copyright and license text.
- Keep host macOS controls in SwiftUI and Android guest interfaces in the
  Android source tree. Host UI work follows
  [`Documentation/macOS-27-UI-Guidelines.md`](Documentation/macOS-27-UI-Guidelines.md).

## Host UI changes

The app targets macOS 27 and the macOS 27 SDK. Read the host UI guide before
editing a macOS surface. Capture the real app before and after the change,
including its normal state, an empty or failure state, and keyboard focus or
navigation when controls are present. Run the UI policy check from the
repository root:

```sh
python3 Scripts/check-macos-ui-policy.py
```

The policy check is a source guardrail. It does not replace runtime or visual
review.

## Validation and review

Run the checks relevant to the files you changed and include the commands and
results in the pull request. Keep claims proportional to the test performed.
For Android image work, identify the image source and whether it contains
Google Play components. Do not publish those components without separate
distribution rights.

Before staging files, inspect the exact Git path list. The repository audit
reports secret-like text, binaries, and machine paths, but it does not decide
license compatibility or make historical QA records suitable for public
release. See [`Documentation/OpenSource.md`](Documentation/OpenSource.md) for
the source and distribution boundaries.

## Pull requests

Describe the user-visible change, its scope, and the checks you ran. Link
relevant issue or test evidence that can be shared with repository readers.
Remove local usernames, absolute paths, private device identifiers, and
account data from the description and attachments.
