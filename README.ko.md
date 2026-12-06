# MeoMeoPlayer

[English](README.md) · [Tiếng Việt](README.vi.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · **한국어**

MeoMeoPlayer는 Apple Silicon Mac에서 Android 16 ARM64를 실행하는 네이티브 macOS 앱입니다. 기기 라이브러리와 각 Android 기기는 별도 앱으로 실행되며, 기기마다 데이터, 설정, Dock 아이콘이 분리됩니다.

| 기기 라이브러리 | 플레이어 창 |
| --- | --- |
| ![MeoMeoPlayer 기기 라이브러리의 목록 보기](Documentation/Screenshots/device-library.jpg) | ![More 메뉴를 연 MeoMeoPlayer 창](Documentation/Screenshots/player-window.jpg) |

## 기능

- Favorites, Recents, 격자 또는 목록 보기, 정렬, 여러 기기 일괄 작업으로 기기를 관리합니다.
- 중지된 기기를 설치된 앱과 데이터까지 복제합니다.
- 각 기기를 별도 플레이어 창에서 실행합니다. 도구 막대에 Back, Home, Recent Apps, Capture, Game Controls가 있습니다.
- More 메뉴에서 APK 설치, 화면 회전, Files & Media, Macros와 플레이어 설정을 사용할 수 있습니다. 상태 막대를 표시하거나 숨길 수 있습니다.
- 기기별 CPU, 메모리, 화면 크기, DPI, 주사율을 설정합니다.
- 키보드와 마우스를 터치 동작에 매핑하고 게임별 프로필을 저장합니다. 매크로를 녹화, 편집, 재생할 수 있습니다.
- 저장된 마지막 화면이 있으면 라이브러리의 기기 행이나 타일에 미리보기를 표시합니다.
- 실행 중인 플레이어에 APK를 놓아 설치할 수 있습니다. 다른 파일은 Android의 `Downloads/MeoMeoPlayer` 폴더로 복사합니다.
- Files & Media에서 선택 사항인 Shared Folder를 활성화한 다음, 파일을 직접 복사할 Mac 폴더를 선택합니다.
- 스크린샷과 동영상을 저장하고 기기 스냅샷을 저장하거나 복원할 수 있습니다.
- 기기별 ADB 및 런타임 진단 도구를 제공합니다.

## 요구 사항

- macOS 27 이상을 실행하는 Apple Silicon Mac.
- 소스 빌드에는 Xcode 27과 macOS 27 SDK, `aapt2` 및 `apksigner`를 포함한 Android SDK 36, 준비된 RuntimeBridge Python 런타임, 현재 platform key로 서명한 MeoMeo Home 및 MeoMeo Root APK가 필요합니다.
- 기기를 만들고 실행하려면 검증된 MeoMeo Android `.meomeosystem` 패키지가 필요합니다. **MeoMeoPlayer → Settings → Runtime**에 설치하세요.

## 소스에서 빌드

필요한 로컬 빌드 입력을 준비한 다음 저장소 루트에서 실행합니다.

```sh
Scripts/embed-python.sh
Scripts/build-app.sh --debug
open "$HOME/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app"
```

앱 빌드는 준비된 APK와 Python 런타임을 사용합니다. Android APK와 `.meomeosystem` 패키지는 별도로 준비하세요. 사전 요구 사항과 서명 방법은 [빌드 및 패키징](Documentation/Build.md)을 참고하세요.

Swift 제품 컴파일만 수행하려면 다음 명령을 실행하세요:

```sh
swift build --product MeoMeoPlayer
```

[빌드 및 패키징](Documentation/Build.md) · [ADB](Documentation/ADB.md) · [타사 고지](THIRD_PARTY_NOTICES.md) · [MIT 라이선스](LICENSE)
