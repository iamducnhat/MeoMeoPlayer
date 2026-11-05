# MeoMeoPlayer

[English](README.md) · [Tiếng Việt](README.vi.md) · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · **한국어**

MeoMeoPlayer는 macOS 27 이상이 필요한 Apple Silicon Mac용 Android 16 ARM64 에뮬레이터입니다. 관리자 앱과 각 Android 기기는 별도의 앱으로 실행됩니다. 각 기기는 자체 데이터와 설정을 가지며 Dock에 개별 아이콘으로 표시됩니다.

현재 알파 버전입니다. 다운로드에는 macOS 앱과 root, MeoMeo Home, Browser, Files, Settings가 포함된 AOSP Android 이미지가 들어 있습니다. Google Play Store와 Google Play 서비스는 포함되지 않습니다.

[릴리스 다운로드](https://github.com/iamducnhat/MeoMeoPlayer/releases) · [빌드 안내](Documentation/Build.md) · [ADB 안내](Documentation/ADB.md)

## 기능

- 여러 Android 기기를 만들고 관리할 수 있습니다. 기기마다 이름과 설정을 따로 지정합니다.
- Apple Silicon의 하드웨어 가속 가상 CPU와 ANGLE Metal을 통해 Host GPU를 사용합니다.
- Android 앱에서 앱별 root 권한을 허용하거나 취소할 수 있습니다.
- 현재 세션에 표시된 serial과 전용 서버 포트로 ADB에 연결합니다. Developer Tools에는 logcat, 프로세스 검사, 요청당 최대 1 MiB의 읽기 전용 메모리 읽기가 포함됩니다.
- 키보드, 마우스, 터치, 휠 입력을 사용할 수 있습니다. 키 매핑 편집기와 별도 프로필을 제공하며 일부 고급 매핑과 컨트롤러 경로는 아직 실제 기기에서 확인하지 않았습니다.
- 매크로를 녹화하고 재생할 수 있습니다. 스크립트를 편집하고 반복 횟수를 설정하거나 재생 중 매크로를 중지할 수 있습니다.
- 기기별로 CPU, RAM, 해상도, DPI, 화면 주사율을 설정합니다. 툴바에는 Back, Home, Recent Apps, Rotate가 있습니다. `⌘⌥R`을 누르면 화면이 회전합니다.
- Home 검색과 앱 서랍에서 앱을 찾을 수 있습니다. Dock은 Home에서만 표시됩니다. Browser는 Android WebView를 사용합니다. 사용자가 설치한 앱에는 App info와 제거 기능이 제공됩니다.
- Mac에서 APK를 설치할 수 있습니다. 관리자 앱과 Settings는 native SwiftUI 컨트롤을 사용하고, 앱 아이콘에는 MeoMeoPlayer의 Icon Composer 에셋을 사용합니다.

키 매핑과 매크로 기능은 구현되어 있습니다. 일부 컨트롤 유형, 게임패드, 트랙패드 제스처, IME 입력에 대한 테스트는 아직 완료되지 않았습니다. 자세한 내용은 [기능 지원 표](Documentation/SettingsSupport.md)를 참고하세요.

## Mac 에뮬레이터 비교

| 항목 | MeoMeoPlayer | Mac용 MuMuPlayer | BlueStacks Air |
| --- | --- | --- | --- |
| 플랫폼 | Apple Silicon, macOS 27 이상 | Apple Silicon | Apple Silicon |
| 여러 기기 | 독립된 기기와 데이터 | 인스턴스 관리와 복제 | 인스턴스 관리와 복제 |
| 키보드와 마우스 | 편집기와 별도 프로필 제공. 일부 고급 컨트롤은 테스트 중 | 사용자 지정 매핑과 게임별 구성 | 프리셋 및 사용자 지정 컨트롤 |
| CPU, RAM, 해상도, DPI | 기기별 설정 | 지원 | 지원 |
| 다운로드에 Google Play 포함 | 아니요. 배포 이미지는 AOSP입니다 | 포함 | 포함 |
| 가격 | 상용 가격 미발표 | 7일 체험판 이후 구독. 가격은 구매 시 표시 | 무료 |

공급업체 정보 확인일은 2026년 11월 4일입니다. [Mac용 MuMu](https://www.mumuplayer.com/help/mac/play-android-games-on-macbook-with-mumuplayer-pro.html), [MuMu 설정 및 여러 인스턴스](https://www.mumuplayer.com/help/mac/multi-instance.html), [MuMu 키 매핑](https://www.mumuplayer.com/help/mac/use-keyboard-mouse-gamepad.html), [MuMu 멤버십](https://www.mumuplayer.com/help/mac/free-trial-and-membership.html), [BlueStacks Air](https://www.bluestacks.com/mac), [BlueStacks Air의 여러 인스턴스](https://support.bluestacks.com/hc/en-us/articles/34711762593037-How-to-create-and-manage-instances-using-the-Multi-instance-Manager-on-BlueStacks-Air), [BlueStacks Air의 Google Play](https://www.bluestacks.com/blog/bluestacks-exclusives/bsair-reddit-discussions-about-android-on-mac-en.html).

MeoMeoPlayer 제품에는 공개된 가격표, Pro 등급 또는 구독이 없습니다. 저장소는 비공개입니다. 타사 구성 요소의 약관은 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)에 있습니다.

## 측정한 성능

아래 테스트는 Apple M3 Pro에서 Host GPU와 ANGLE Metal을 사용했습니다. 이미지와 작업 부하가 서로 달라 MuMu 또는 BlueStacks Air와 직접 비교할 수 있는 통제된 벤치마크는 아닙니다.

| 작업 부하 | 결과 |
| --- | --- |
| Android 16 AOSP V27 콜드 부팅, 1600 × 900 | 테스트 시작 후 약 52.1초에 첫 프레임 표시 |
| UI 검사 후 V27 모니터링 | 900초, 180개 샘플. 해당 실행 중 모니터링 대상 프로세스에서 ANR 없음 |
| V27 DPI 및 텍스트 크기 조정 | DPI 120/320/640, 텍스트 200%, DPI 640과 텍스트 200% 조합을 확인하고 원래 설정 복원 |
| GPU0045 작업 부하 | 120초씩 10회, 총 약 20분. 측정 범위에서 GL 오류 0건, Metal 오류 0건 |
| GPU0046에서 Vinhomes Resident | 약 20분 동안 앱을 4회 다시 실행. 수정 대상이었던 그래픽 오류는 재발하지 않음. 로그인 화면에서 테스트 종료 |

일반 디스플레이 경로는 MMAP을 사용하고 CPU에서 픽셀을 복사합니다. IOSurface는 실험 단계입니다. 게임에서 240 FPS, 네이티브와 동등한 지연 시간, 다른 에뮬레이터보다 적은 총 RAM 사용량은 확인된 결과가 없습니다.

보고서: [GPU0045](Documentation/GPU0045-20261026-QA.md), [GPU0046](Documentation/GPU0046-Vinhomes-Resident-QA.md), [Android V27 결과](Documentation/WorkQueue.md).

## 설치 및 사용

1. Releases에서 macOS 27 / Apple Silicon 패키지를 다운로드하고 제공된 체크섬을 확인합니다.
2. DMG를 열고 실행하기 전에 `MeoMeoPlayer.app`을 `/Applications`로 복사합니다. DMG에는 앱과 앱에 포함된 AOSP Android 이미지가 들어 있습니다.
3. MeoMeoPlayer를 엽니다. 기본 Android 시스템이 설치되어 있지 않으면 관리자 앱이 DMG에 포함된 AOSP 이미지를 설치합니다. 비공개로 보유한 Google 지원 이미지를 포함해 기존 시스템은 보존됩니다. 기존 시스템이 유효하지 않으면 명시적인 복구가 필요하며 앱이 자동으로 교체하지 않습니다. 시스템 설치만으로 VM이 시작되지는 않습니다. Android 기기를 만든 다음 Start를 선택합니다.
4. APK를 설치하거나 Android에서 Browser를 엽니다. 툴바에서 Back, Home, Recent Apps와 화면 회전을 사용할 수 있습니다.
5. ADB를 사용하려면 Developer Tools → ADB를 열고 현재 세션에 표시된 명령을 복사합니다. 앱에 표시된 서버 포트와 serial을 사용합니다.

알파 버전은 ad-hoc 서명되어 있으며 notarization을 거치지 않았습니다. 배포본에는 계정, 기존 기기의 사용자 데이터, ADB 인증 키가 들어 있지 않습니다. Root를 사용해도 Play Protect 인증이나 Play Integrity 판정을 받을 수 있는 것은 아니며 모든 게임과 앱의 호환성이 보장되지는 않습니다.

## 알려진 문제

- SIM 및 전화 통신 초기화 중 일부 콜드 부팅에서 Phone ANR이 발생합니다. V27 IOSurface 실행은 GPU 작업 부하가 시작되기 전에 이 단계에서 멈췄습니다.
- DPI 640에서는 알림 아이콘 영역(notification shelf)이 Quick Settings 하단 영역과 겹칠 수 있습니다. 밀도를 변경한 뒤 Recent Apps의 일부 미리보기에는 어긋난 줄무늬가 남을 수 있습니다.
- 창 크기 조정 반응성, 입력 지연, 컨트롤러, IME는 실제 하드웨어에서 더 확인해야 합니다. 앱 호환성은 앱과 이미지에 따라 다릅니다.

[작업 대기열](Documentation/WorkQueue.md)에 문제와 테스트 결과가 기록되어 있습니다. macOS 변경에는 [macOS UI 기여 가이드](Documentation/macOS-27-UI-Guidelines.md)가 적용됩니다. [Android 배포 안내](Documentation/Releases/Android-Distribution.md)에서 Android 릴리스와 소스 자료를 확인할 수 있습니다.

## README 번역

영어 README를 기준으로 삼습니다. 번역을 수정할 때는 기능 상태, 측정값, 제한 사항, 소스 링크를 이 파일과 일치시켜 주세요. 위의 언어 링크는 README 사이를 이동하며 앱의 인터페이스 언어를 바꾸지는 않습니다.
