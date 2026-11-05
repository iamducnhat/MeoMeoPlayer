# MeoMeoPlayer

[English](README.md) · [Tiếng Việt](README.vi.md) · **简体中文** · [日本語](README.ja.md) · [한국어](README.ko.md)

MeoMeoPlayer 是一款面向 Apple Silicon Mac 的 Android 16 ARM64 模拟器，要求 macOS 27 或更高版本。管理器和每台 Android 设备分别作为独立应用运行。每台设备都有自己的数据、设置和 Dock 图标。

这是一个 alpha 版本。下载包包含 macOS 应用和 AOSP Android 镜像，预装 root、MeoMeo Home、Browser、Files 和 Settings。镜像不包含 Google Play Store 和 Google Play 服务。

[下载发行版](https://github.com/iamducnhat/MeoMeoPlayer/releases) · [构建指南](Documentation/Build.md) · [ADB 指南](Documentation/ADB.md)

## 功能

- 创建和管理多台 Android 设备，为每台设备单独设置名称和配置。
- 通过 ANGLE Metal 使用主机 GPU，并在 Apple Silicon 上使用硬件加速的虚拟 CPU。
- 使用 Android 应用管理 root 权限，可针对单个应用授予或撤销权限。
- 通过当前会话的序列号和私有服务器端口连接 ADB。Developer Tools 提供 logcat、进程检查，以及每次最多读取 1 MiB 的只读内存读取功能。
- 使用键盘、鼠标、触控和滚轮输入，并通过按键映射编辑器设置独立配置文件。部分高级映射和手柄输入路径仍需在实际硬件上验收。
- 录制和重放宏、编辑宏脚本、设置重复次数，并在播放过程中停止宏。
- 为每台设备配置 CPU、RAM、分辨率、DPI 和刷新率。工具栏提供 Back、Home、Recent Apps 和 Rotate；按 `⌘⌥R` 可旋转显示方向。
- 通过 Home 搜索和应用抽屉查找应用。Dock 只在 Home 显示。Browser 使用 Android WebView。用户安装的应用可查看 App info 并卸载。
- 从 Mac 安装 APK。管理器和 Settings 使用原生 SwiftUI 控件；应用图标使用 MeoMeoPlayer 的 Icon Composer 素材。

按键映射和宏功能已经实现。部分控制类型、游戏手柄、触控板手势和 IME 输入尚未完成验收测试。详情请见[功能支持表](Documentation/SettingsSupport.md)。

## Mac 模拟器对比

| 类别 | MeoMeoPlayer | MuMuPlayer for Mac | BlueStacks Air |
| --- | --- | --- | --- |
| 平台 | Apple Silicon，macOS 27+ | Apple Silicon | Apple Silicon |
| 多设备 | 设备和数据相互独立 | 支持实例管理和克隆 | 支持实例管理和克隆 |
| 键盘和鼠标 | 编辑器和独立配置文件；部分高级控制仍在测试 | 自定义映射和游戏方案 | 预设和自定义控制 |
| CPU、RAM、分辨率、DPI | 每台设备单独设置 | 支持 | 支持 |
| 下载包是否包含 Google Play | 不包含，发行镜像基于 AOSP | 包含 | 包含 |
| 价格 | 尚未公布商业定价 | 7 天试用后订阅；购买时显示价格 | 免费 |

供应商信息核对日期：2026 年 11 月 4 日：[MuMu for Mac](https://www.mumuplayer.com/help/mac/play-android-games-on-macbook-with-mumuplayer-pro.html)、[MuMu 设置和多开实例](https://www.mumuplayer.com/help/mac/multi-instance.html)、[MuMu 按键映射](https://www.mumuplayer.com/help/mac/use-keyboard-mouse-gamepad.html)、[MuMu 会员](https://www.mumuplayer.com/help/mac/free-trial-and-membership.html)、[BlueStacks Air](https://www.bluestacks.com/mac)、[BlueStacks Air 多开实例](https://support.bluestacks.com/hc/en-us/articles/34711762593037-How-to-create-and-manage-instances-using-the-Multi-instance-Manager-on-BlueStacks-Air)、[BlueStacks Air 上的 Google Play](https://www.bluestacks.com/blog/bluestacks-exclusives/bsair-reddit-discussions-about-android-on-mac-en.html)。

MeoMeoPlayer 尚未公布价目表、Pro 版本或订阅方案。代码仓库为私有。第三方组件的许可条款见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 实测性能

以下测试使用 Apple M3 Pro 和主机 GPU / ANGLE Metal。测试使用了不同镜像和负载，结果不能作为与 MuMu 或 BlueStacks Air 的受控基准对比。

| 负载 | 结果 |
| --- | --- |
| Android 16 AOSP V27 冷启动，1600 × 900 | 从测试开始到显示第一帧约 52.1 秒 |
| V27 界面检查后的持续监测 | 900 秒，180 个样本；该次运行中受监测进程未发生 ANR |
| V27 DPI 和文字缩放 | DPI 120/320/640、文字 200%，以及 DPI 640 配合文字 200%；结束后已恢复原设置 |
| GPU0045 负载 | 运行 10 次，每次 120 秒，总计约 20 分钟；测量范围内有 0 个 GL 错误和 0 个 Metal 错误 |
| 使用 GPU0046 运行 Vinhomes Resident | 约 20 分钟，重新启动 4 次；修复涉及的图形故障未再次出现。测试在登录界面停止 |

常规显示路径使用 MMAP，并由 CPU 复制像素。IOSurface 仍处于实验阶段。目前没有经验证的游戏 240 FPS、接近原生的延迟，或总 RAM 使用量低于其他模拟器的结果。

报告：[GPU0045](Documentation/GPU0045-20261026-QA.md)、[GPU0046](Documentation/GPU0046-Vinhomes-Resident-QA.md)、[Android V27 结果](Documentation/WorkQueue.md)。

## 安装和使用

1. 从 Releases 下载适用于 macOS 27 / Apple Silicon 的安装包，并验证随包提供的校验和。
2. 打开 DMG，在启动前将 `MeoMeoPlayer.app` 复制到 `/Applications`。DMG 内含应用和嵌入的 AOSP Android 镜像。
3. 打开 MeoMeoPlayer。如果默认位置尚未安装 Android system，管理器会安装内嵌的 AOSP 镜像。现有 system（包括个人持有的 Google 镜像）会保留。若现有 system 无效，需要明确选择修复；应用不会自动替换它。安装 system 不会启动虚拟机。先创建一台 Android 设备，再选择 Start。
4. 安装 APK，或在 Android 中打开 Browser。使用工具栏中的 Back、Home、Recent Apps 和 Rotate。
5. 使用 ADB 时，打开 Developer Tools → ADB，并复制当前会话对应的命令。使用应用显示的服务器端口和序列号。

此 alpha 版本使用 ad-hoc 签名，尚未经过 notarization。发行包不含账户、已有的设备用户数据或 ADB 身份验证密钥。Root 不代表设备通过 Play Protect 认证、获得 Play Integrity 判定，或兼容所有游戏和应用。

## 已知问题

- 部分冷启动会在 SIM/电话服务初始化期间遇到 Phone ANR。V27 的 IOSurface 测试在 GPU 负载开始前停在了这一阶段。
- DPI 640 时，通知图标区域（notification shelf）可能与 Quick Settings 底部区域重叠。更改密度后，部分 Recent Apps 缩略图仍会留下错位条带。
- 窗口缩放响应、输入延迟、游戏手柄和 IME 仍需在真实硬件上进一步测试。应用兼容性取决于具体应用和镜像。

[工作队列](Documentation/WorkQueue.md)记录了问题和测试结果。[macOS UI 贡献指南](Documentation/macOS-27-UI-Guidelines.md)规定了主机端改动的要求。[Android 发行说明](Documentation/Releases/Android-Distribution.md)介绍 Android 发行版及其源代码材料。

## README 翻译

英文版是参考版本。更新翻译时，请保持功能状态、测量结果、限制和源链接与英文版一致。上方的语言链接用于切换 README，不会改变应用界面语言。
