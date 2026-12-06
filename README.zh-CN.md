# MeoMeoPlayer

[English](README.md) · [Tiếng Việt](README.vi.md) · **简体中文** · [日本語](README.ja.md) · [한국어](README.ko.md)

MeoMeoPlayer 是一款原生 macOS 应用，可在 Apple Silicon Mac 上运行 Android 16 ARM64。设备库和每台 Android 设备分别作为独立应用运行，各设备拥有独立的数据、设置和 Dock 图标。

| 设备库 | 播放器窗口 |
| --- | --- |
| ![MeoMeoPlayer 设备库列表视图](Documentation/Screenshots/device-library.jpg) | ![MeoMeoPlayer 播放器窗口及展开的 More 菜单](Documentation/Screenshots/player-window.jpg) |

## 功能

- 在设备库中管理设备，使用 Favorites、Recents、网格或列表视图、排序和多设备操作。
- 克隆已停止的设备，包括已安装的应用和数据。
- 在独立的播放器窗口中打开每台设备。工具栏提供 Back、Home、Recent Apps、Capture 和 Game Controls。
- 在 More 菜单中使用安装 APK、旋转屏幕、Files & Media、Macros 和播放器设置。可以显示或隐藏状态栏。
- 分别配置各设备的 CPU、内存、显示尺寸、像素密度和刷新率。
- 将键盘和鼠标映射到触控操作，按游戏保存配置，并录制、编辑和重放宏。
- 有已保存的最近屏幕画面时，在设备列表行或网格卡片中显示预览。
- 将 APK 拖到正在运行的播放器中即可安装。拖入其他文件可将其复制到 Android 的 `Downloads/MeoMeoPlayer` 文件夹。
- 在 Files & Media 中启用可选的 Shared Folder，然后选择 Mac 文件夹进行手动文件复制。
- 截屏、录制视频，以及保存或恢复设备快照。
- 使用 ADB 和运行时诊断工具查看设备状态。

## 系统要求

- 搭载 Apple Silicon 且运行 macOS 27 或更高版本的 Mac。
- 从源码构建需要 Xcode 27 和 macOS 27 SDK、包含 `aapt2` 与 `apksigner` 的 Android SDK 36、已准备好的 RuntimeBridge Python 运行时，以及使用当前平台密钥签名的 MeoMeo Home 和 MeoMeo Root APK。
- 创建并启动设备需要已验证的 MeoMeo Android `.meomeosystem` 系统包，请在 **MeoMeoPlayer → Settings → Runtime** 中提供。

## 从源码构建

准备好本机所需的构建输入后，在仓库根目录运行：

```sh
Scripts/embed-python.sh
Scripts/build-app.sh --debug
open "$HOME/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app"
```

应用构建会使用已准备好的 APK 和 Python 运行时。请单独准备 Android APK 和 `.meomeosystem` 系统包。构建要求和签名说明请见[构建与打包](Documentation/Build.md)。

仅编译 Swift 产品时，可运行：

```sh
swift build --product MeoMeoPlayer
```

[构建与打包](Documentation/Build.md) · [ADB](Documentation/ADB.md) · [第三方软件声明](THIRD_PARTY_NOTICES.md) · [MIT 许可证](LICENSE)
