# MeoMeo SystemUI Probe

This is a small ordinary Android 16 APK for validating the guest's real
SystemUI surfaces. It contains no fake status bar, notification shade, media
player, or wallpaper preview. Each control calls the platform permission,
notification, media-session, or wallpaper service directly.

Build it offline with:

```sh
GuestTools/SystemUIProbe/build.sh --output /tmp/MeoMeoSystemUIProbe.apk
```

The build needs Android SDK 36, build-tools 36.1.0, `javac`, `d8`, `aapt2`,
`zipalign`, `apksigner`, and `keytool`. It never installs the APK or starts a
guest.

The probe keeps its native `ScrollView` content inside the current system
window insets. Status-bar, display-cutout, navigation-bar, and IME insets are
applied to the viewport and the viewport clips to that padding, so large font
scales can scroll to a control without placing its hit target underneath a
system surface. The layout does not cap the user's density or font scale.

Camera and notification permissions are requested only after an explicit tap.
The media control creates a real `MediaSession` and media-style notification
after notification permission is granted.

The optional physical-navigation QA mode is a separate, non-scrollable native
surface. It is selected only by the navigation runner and leaves the ordinary
probe layout unchanged:

```sh
adb shell am start -n dev.meomeoplayer.systemuiprobe/.MainActivity \\
  --es meomeo_mode physical_navigation
```

The mode exposes one fixed accessibility marker and no `ScrollView`, so a
bottom or side edge swipe cannot be mistaken for scrolling the probe's normal
form. It is a test surface, not a replacement for the guest launcher or
SystemUI navigation implementation.

Wallpaper validation uses only this app's external-files directory. Place a
test image at the app's `Pictures/wallpaper.jpg`, then start the activity with:

```sh
adb shell am start -n dev.meomeoplayer.systemuiprobe/.MainActivity \
  --es action wallpaper \
  --es filename wallpaper.jpg
```

An absolute filename is accepted only when it resolves inside the same app
external-files directory. The app checks dimensions using bounds only and then
streams the file through `WallpaperManager.setStream`; it does not decode the
full image into an in-memory bitmap and does not request storage permissions.
