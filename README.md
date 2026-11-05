# MeoMeoPlayer

**English** · [Tiếng Việt](README.vi.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

MeoMeoPlayer is an Android 16 ARM64 emulator for Apple Silicon Macs, requiring macOS 27 or newer. The manager and each Android device run as separate apps. Each device has its own data, settings and Dock icon.

This is an alpha release. The download includes the macOS app and an AOSP Android image with root, MeoMeo Home, Browser, Files and Settings. Google Play Store and Google Play services are not included.

[Download releases](https://github.com/iamducnhat/MeoMeoPlayer/releases) · [Build guide](Documentation/Build.md) · [ADB guide](Documentation/ADB.md)

## Features

- Create and manage multiple Android devices with separate names and configurations.
- Use the Host GPU through ANGLE Metal, with hardware-accelerated virtual CPUs on Apple Silicon.
- Manage root access through an Android app that grants and revokes permissions for individual apps.
- Connect through ADB using the serial and private server port for the current session. Developer Tools includes logcat, process inspection and read-only memory reads of up to 1 MiB per request.
- Use keyboard, mouse, touch and wheel input, with a key-mapping editor and separate profiles. Some advanced mappings and controller paths still need testing on real hardware.
- Record and replay macros, edit their scripts, set repeat counts and stop playback while it is running.
- Configure CPU, RAM, resolution, DPI and refresh rate per device. The toolbar includes Back, Home, Recent Apps and Rotate; `⌘⌥R` rotates the display.
- Find apps through Home search and the app drawer. The dock appears only on Home. Browser uses Android WebView. User-installed apps have App info and uninstall actions.
- Install APKs from your Mac. The manager and Settings use native SwiftUI controls; app icons use MeoMeoPlayer's Icon Composer assets.

Key mapping and macros are implemented. Testing remains incomplete for some control types, gamepads, trackpad gestures and IME input. See the [feature support table](Documentation/SettingsSupport.md) for details.

## Mac comparison

| Category | MeoMeoPlayer | MuMuPlayer for Mac | BlueStacks Air |
| --- | --- | --- | --- |
| Platform | Apple Silicon, macOS 27+ | Apple Silicon | Apple Silicon |
| Multiple devices | Independent devices and data | Instance management and cloning | Instance management and cloning |
| Keyboard and mouse | Editor and separate profiles; some advanced controls remain under test | Custom mappings and game schemes | Preset and custom controls |
| CPU, RAM, resolution, DPI | Per-device settings | Supported | Supported |
| Google Play in the download | No; the distributed image is AOSP | Included | Included |
| Price | Commercial pricing has not been announced | Subscription after a 7-day trial; pricing shown at purchase | Free |

Vendor information checked on November 4, 2026: [MuMu for Mac](https://www.mumuplayer.com/help/mac/play-android-games-on-macbook-with-mumuplayer-pro.html), [MuMu settings and multiple instances](https://www.mumuplayer.com/help/mac/multi-instance.html), [MuMu mappings](https://www.mumuplayer.com/help/mac/use-keyboard-mouse-gamepad.html), [MuMu membership](https://www.mumuplayer.com/help/mac/free-trial-and-membership.html), [BlueStacks Air](https://www.bluestacks.com/mac), [BlueStacks Air multiple instances](https://support.bluestacks.com/hc/en-us/articles/34711762593037-How-to-create-and-manage-instances-using-the-Multi-instance-Manager-on-BlueStacks-Air), [Google Play on BlueStacks Air](https://www.bluestacks.com/blog/bluestacks-exclusives/bsair-reddit-discussions-about-android-on-mac-en.html).

MeoMeoPlayer has no published price list, Pro tier or subscription in the product. The repository is private. Third-party component terms are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Measured performance

These runs used an Apple M3 Pro with Host GPU / ANGLE Metal. They used different images and workloads, so the results are not a controlled benchmark against MuMu or BlueStacks Air.

| Workload | Result |
| --- | --- |
| Android 16 AOSP V27 cold boot, 1600 × 900 | First frame approximately 52.1 seconds after the test began |
| V27 monitoring after UI checks | 900 seconds, 180 samples, no ANR in the monitored processes during that run |
| V27 DPI and text scaling | DPI 120/320/640, 200% text, and DPI 640 combined with 200% text; original settings restored |
| GPU0045 workload | 10 runs × 120 seconds, approximately 20 minutes in total; 0 GL errors and 0 Metal errors within the measurement scope |
| Vinhomes Resident with GPU0046 | Approximately 20 minutes and 4 relaunch cycles; the graphics fault addressed by the fix did not recur. Testing stopped at the login screen |

The normal display path uses MMAP and copies pixels on the CPU. IOSurface remains experimental. There is no verified result for 240 FPS in games, native-equivalent latency or lower total RAM use than other emulators.

Reports: [GPU0045](Documentation/GPU0045-20261026-QA.md), [GPU0046](Documentation/GPU0046-Vinhomes-Resident-QA.md), [Android V27 results](Documentation/WorkQueue.md).

## Install and use

1. Download the macOS 27 / Apple Silicon package from Releases and verify the supplied checksum.
2. Open the DMG and copy `MeoMeoPlayer.app` to `/Applications` before launching it. The DMG contains the app and its embedded AOSP Android image.
3. Open MeoMeoPlayer. If no canonical Android system is installed, the manager installs the embedded AOSP image. An existing system, including a privately held Google-enabled image, is preserved. An invalid existing system requires explicit repair; the app does not replace it automatically. System installation does not start a VM. Create an Android device, then choose Start.
4. Install an APK or open Browser in Android. Use the toolbar for Back, Home, Recent Apps and rotation.
5. For ADB, open Developer Tools → ADB and copy the command for the current session. Use the server port and serial shown by the app.

The alpha uses an ad-hoc signature and is not notarized. The distribution contains no accounts, existing device userdata or ADB authentication keys. Root does not provide Play Protect certification, a Play Integrity verdict or compatibility with every game and app.

## Known issues

- Some cold boots encounter a Phone ANR during SIM/telephony initialization. The V27 IOSurface run stopped at this stage before its GPU workload began.
- At DPI 640, the notification shelf can overlap the Quick Settings footer. Some Recent Apps thumbnails retain a misaligned strip after density changes.
- Resize responsiveness, input latency, controllers and IME need further testing on real hardware. App compatibility depends on the app and image.

The [work queue](Documentation/WorkQueue.md) records issues and test results. The [macOS UI contribution guide](Documentation/macOS-27-UI-Guidelines.md) governs host changes. [Android distribution](Documentation/Releases/Android-Distribution.md) describes the Android release and its source materials.

## README translations

English is the reference version. When updating a translation, keep feature status, measurements, limitations and source links consistent with this file. The language links above switch the README; they do not change the app's interface language.
