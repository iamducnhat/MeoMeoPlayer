# MeoMeoPlayer

**English** · [Tiếng Việt](README.vi.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

MeoMeoPlayer is a native macOS app for running Android 16 ARM64 on Apple silicon Macs. The device library and each Android device run as separate apps, with separate device data, settings, and Dock icons.

| Device library | Player window |
| --- | --- |
| ![MeoMeoPlayer device library in list view](Documentation/Screenshots/device-library.jpg) | ![MeoMeoPlayer window with the More menu open](Documentation/Screenshots/player-window.jpg) |

## Features

- Manage devices from a library with Favorites, Recents, grid or list views, sorting, and multi-device actions.
- Clone a stopped device, including its installed apps and data.
- Open each device in its own player window. Use Back, Home, and Recent Apps, with Capture and Game Controls in the toolbar.
- Use More for APK installation, display rotation, Files & Media, Macros, and player settings. Show or hide the player status bar.
- Configure each device's CPU, memory, display size, density, and refresh rate.
- Map keyboard and mouse input to touch controls, save game profiles, and record, edit, and replay macros.
- Show a device's last saved screen in its library row or tile when available.
- Drop an APK onto a running player to install it. Drop other files to copy them into Android's `Downloads/MeoMeoPlayer` folder.
- Enable the optional Shared Folder in Files & Media, then choose a Mac folder for explicit file copies.
- Capture screenshots and video, and save or restore device snapshots.
- Use ADB and runtime diagnostics for a device.

## Requirements

- Apple silicon Mac running macOS 27 or later.
- To build from source: Xcode 27 with the macOS 27 SDK, Android SDK 36 tools including `aapt2` and `apksigner`, the provisioned RuntimeBridge Python runtime, and current platform-signed MeoMeo Home and MeoMeo Root APKs.
- To create and start devices: provide a verified MeoMeo Android `.meomeosystem` package in **MeoMeoPlayer → Settings → Runtime**.

## Build from source

After preparing the required local build inputs, run these commands from the repository root:

```sh
Scripts/embed-python.sh
Scripts/build-app.sh --debug
open "$HOME/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app"
```

The app build uses the prepared APKs and Python runtime. Prepare Android APKs and the `.meomeosystem` package separately. See [Build and packaging](Documentation/Build.md) for prerequisites and signing details.

To compile the Swift product without app packaging:

```sh
swift build --product MeoMeoPlayer
```

[Build and packaging](Documentation/Build.md) · [ADB](Documentation/ADB.md) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [MIT License](LICENSE)
