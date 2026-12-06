# MeoMeoPlayer

[English](README.md) · [Tiếng Việt](README.vi.md) · [简体中文](README.zh-CN.md) · **日本語** · [한국어](README.ko.md)

MeoMeoPlayerは、Apple Silicon搭載MacでAndroid 16 ARM64を実行するネイティブmacOSアプリです。ライブラリ管理アプリと各Androidデバイスは別々のアプリとして動作し、デバイスごとにデータ、設定、Dockアイコンを持ちます。

| デバイスライブラリ | プレイヤーウインドウ |
| --- | --- |
| ![MeoMeoPlayer のデバイスライブラリのリスト表示](Documentation/Screenshots/device-library.jpg) | ![More メニューを開いた MeoMeoPlayer のウインドウ](Documentation/Screenshots/player-window.jpg) |

## 機能

- Favorites、Recents、グリッド／リスト表示、並べ替え、複数デバイスの一括操作に対応したライブラリでデバイスを管理します。
- 停止中のデバイスを、インストール済みアプリとデータを含めて複製できます。
- 各デバイスを専用プレイヤーウィンドウで開けます。ツールバーにはBack、Home、Recent Apps、Capture、Game Controlsがあります。
- MoreメニューにはAPKインストール、画面回転、Files & Media、Macros、プレイヤー設定があります。ステータスバーは表示／非表示を切り替えられます。
- CPU、メモリ、画面サイズ、DPI、リフレッシュレートをデバイスごとに設定できます。
- キーボードやマウスをタッチ操作に割り当て、ゲームごとのプロファイルを保存できます。マクロの記録、編集、再生にも対応します。
- 保存済みの最新画面がある場合、デバイス行やタイルにプレビューを表示します。
- APKを実行中のプレイヤーにドロップしてインストールできます。他のファイルはAndroidの `Downloads/MeoMeoPlayer` フォルダーにコピーします。
- Files & MediaでオプションのShared Folderを有効にし、明示的にファイルをコピーするMac上のフォルダーを選択します。
- スクリーンショットと動画の保存、デバイススナップショットの保存と復元ができます。
- 各デバイスのADBとランタイム診断ツールを利用できます。

## 必要条件

- macOS 27以降を搭載したApple Silicon Mac。
- ソースからビルドするには、Xcode 27とmacOS 27 SDK、`aapt2`と`apksigner`を含むAndroid SDK 36、準備済みのRuntimeBridge Pythonランタイム、現在のplatform keyで署名されたMeoMeo HomeとMeoMeo RootのAPKが必要です。
- デバイスの作成と起動には、検証済みのMeoMeo Android `.meomeosystem`パッケージが必要です。**MeoMeoPlayer → Settings → Runtime**からインストールしてください。

## ソースからビルド

必要なビルド入力を用意した後、リポジトリのルートで実行します。

```sh
Scripts/embed-python.sh
Scripts/build-app.sh --debug
open "$HOME/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app"
```

アプリのビルドには、準備済みのAPKとPythonランタイムを使います。Android APKと`.meomeosystem`パッケージは別途用意してください。前提条件と署名方法は[ビルドとパッケージ](Documentation/Build.md)を参照してください。

Swiftのコンパイルだけを行う場合：

```sh
swift build --product MeoMeoPlayer
```

[ビルドとパッケージ](Documentation/Build.md) · [ADB](Documentation/ADB.md) · [サードパーティ通知](THIRD_PARTY_NOTICES.md) · [MITライセンス](LICENSE)
