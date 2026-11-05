# MeoMeoPlayer

[English](README.md) · [Tiếng Việt](README.vi.md) · [简体中文](README.zh-CN.md) · **日本語** · [한국어](README.ko.md)

MeoMeoPlayerは、Apple Silicon搭載Mac向けのAndroid 16 ARM64エミュレーターです。macOS 27以降が必要です。管理アプリと各Androidデバイスは別々のアプリとして動作し、デバイスごとにデータ、設定、Dockアイコンを持ちます。

現在はアルファ版です。ダウンロードにはmacOSアプリと、root、MeoMeo Home、Browser、Files、Settingsを含むAOSP Androidイメージが入っています。Google Play StoreとGoogle Play servicesは含まれていません。

[リリースをダウンロード](https://github.com/iamducnhat/MeoMeoPlayer/releases) · [ビルドガイド](Documentation/Build.md) · [ADBガイド](Documentation/ADB.md)

## 主な機能

- Androidデバイスを複数作成して管理できます。名前や設定はデバイスごとに分けられます。
- Apple Silicon上のハードウェア支援仮想CPUと、ANGLE Metal経由のHost GPUを使用します。
- Androidアプリからrootアクセスを管理し、アプリごとに許可や取り消しができます。
- 現在のセッションに表示されるシリアル番号と専用サーバーポートでADB接続できます。Developer Toolsにはlogcat、プロセス確認、リクエストあたり最大1 MiBの読み取り専用メモリ読み出しがあります。
- キーボード、マウス、タッチ、ホイール入力に対応し、キー割り当てエディターと個別プロファイルを備えています。一部の高度な割り当てやコントローラー操作は、実機での受け入れテストが残っています。
- マクロを記録・再生し、スクリプトを編集できます。繰り返し回数を設定し、再生中に停止することもできます。
- デバイスごとにCPU、RAM、解像度、DPI、リフレッシュレートを設定できます。ツールバーには戻る、ホーム、最近使ったアプリ、画面回転があり、`⌘⌥R`で画面を回転します。
- ホーム画面の検索やアプリドロワーからアプリを探せます。Dockはホーム画面にだけ表示されます。BrowserはAndroid WebViewを使用します。ユーザーがインストールしたアプリには、アプリ情報とアンインストールの操作があります。
- MacからAPKをインストールできます。管理アプリとSettingsはネイティブSwiftUIのコントロールを使い、アプリアイコンにはMeoMeoPlayerのIcon Composerアセットを使っています。

キー割り当てとマクロは実装済みです。一部のコントロール、ゲームパッド、トラックパッドジェスチャ、IME入力については受け入れテストが完了していません。詳しくは[機能対応表](Documentation/SettingsSupport.md)を参照してください。

## Mac向けエミュレーターの比較

| 項目 | MeoMeoPlayer | MuMuPlayer for Mac | BlueStacks Air |
| --- | --- | --- | --- |
| 対応環境 | Apple Silicon、macOS 27以降 | Apple Silicon | Apple Silicon |
| 複数デバイス | 独立したデバイスとデータ | インスタンス管理と複製 | インスタンス管理と複製 |
| キーボードとマウス | エディターと個別プロファイル。一部の高度な操作はテスト中 | カスタム割り当てとゲーム別スキーム | プリセットとカスタム操作 |
| CPU、RAM、解像度、DPI | デバイスごとに設定可能 | 対応 | 対応 |
| ダウンロード版にGoogle Playを同梱 | なし。配布イメージはAOSP | 同梱 | 同梱 |
| 価格 | 製品の価格は未発表 | 7日間のトライアル後はサブスクリプション。購入時に価格を表示 | 無料 |

各社の情報は2026年11月4日に確認しました：[MuMu for Mac](https://www.mumuplayer.com/help/mac/play-android-games-on-macbook-with-mumuplayer-pro.html)、[MuMuの設定と複数インスタンス](https://www.mumuplayer.com/help/mac/multi-instance.html)、[MuMuのキー割り当て](https://www.mumuplayer.com/help/mac/use-keyboard-mouse-gamepad.html)、[MuMuのメンバーシップ](https://www.mumuplayer.com/help/mac/free-trial-and-membership.html)、[BlueStacks Air](https://www.bluestacks.com/mac)、[BlueStacks Airの複数インスタンス](https://support.bluestacks.com/hc/en-us/articles/34711762593037-How-to-create-and-manage-instances-using-the-Multi-instance-Manager-on-BlueStacks-Air)、[BlueStacks AirのGoogle Play](https://www.bluestacks.com/blog/bluestacks-exclusives/bsair-reddit-discussions-about-android-on-mac-en.html)。

MeoMeoPlayerには、公開済みの価格表、Proプラン、サブスクリプションはありません。リポジトリは非公開です。サードパーティーコンポーネントの利用条件は[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)に記載しています。

## 実測パフォーマンス

以下はApple M3 ProでHost GPU / ANGLE Metalを使って実施した測定です。イメージと負荷条件が異なるため、MuMuやBlueStacks Airとの比較ベンチマークではありません。

| 負荷 | 結果 |
| --- | --- |
| Android 16 AOSP V27のコールドブート、1600 × 900 | テスト開始から初回フレームまで約52.1秒 |
| UI確認後のV27モニタリング | 900秒、180サンプル。その実行中、監視対象プロセスでANRは記録されませんでした |
| V27のDPIと文字サイズ | DPI 120/320/640、文字サイズ200%、DPI 640と文字サイズ200%の組み合わせを確認。元の設定に復元済み |
| GPU0045の負荷試験 | 120秒の試験を10回、合計約20分。測定範囲内でGLエラー0件、Metalエラー0件 |
| GPU0046でのVinhomes Resident | 約20分、再起動4サイクル。修正対象のグラフィックス障害は再発しませんでした。ログイン画面で試験を終了 |

通常の画面転送経路はMMAPを使い、CPU上でピクセルをコピーします。IOSurfaceは実験段階です。ゲームでの240 FPS、ネイティブ同等の遅延、他のエミュレーターより少ない総RAM使用量を裏付ける測定結果はありません。

レポート：[GPU0045](Documentation/GPU0045-20261026-QA.md)、[GPU0046](Documentation/GPU0046-Vinhomes-Resident-QA.md)、[Android V27の結果](Documentation/WorkQueue.md)。

## インストールと使い方

1. ReleasesからmacOS 27 / Apple Silicon向けパッケージをダウンロードし、同梱のチェックサムを確認します。
2. DMGを開き、起動する前に`MeoMeoPlayer.app`を`/Applications`へコピーします。DMGにはアプリと内蔵AOSP Androidイメージが入っています。
3. MeoMeoPlayerを開きます。標準のAndroidシステムがインストールされていない場合、管理アプリが内蔵AOSPイメージをインストールします。個人用に保持しているGoogle対応イメージを含め、既存のシステムはそのまま残ります。既存システムが無効な場合は、明示的な修復操作が必要です。アプリが自動で置き換えることはありません。システムをインストールしてもVMは起動しません。Androidデバイスを作成し、Startを選択してください。
4. APKをインストールするか、AndroidでBrowserを開きます。ツールバーから戻る、ホーム、最近使ったアプリ、画面回転を操作できます。
5. ADBを使うには、Developer Tools → ADBを開き、現在のセッション用コマンドをコピーします。アプリに表示されるサーバーポートとシリアル番号を使います。

アルファ版はアドホック署名で、ノータライズされていません。配布物にはアカウント、既存デバイスのユーザーデータ、ADB認証キーは含まれていません。root自体がPlay Protect認定やPlay Integrity判定を提供することはありません。すべてのゲームやアプリとの互換性も保証されていません。

## 既知の問題

- SIM / テレフォニーの初期化中に、コールドブートでPhoneのANRが発生することがあります。V27のIOSurface試験では、GPU負荷試験の開始前にこの段階で停止しました。
- DPI 640では、通知シェルフがQuick Settingsのフッターに重なることがあります。密度を変更した後、一部の最近使ったアプリのサムネイルに位置ずれした帯が残ります。
- ウィンドウのリサイズ応答、入力遅延、コントローラー、IMEは、実機での追加テストが必要です。アプリの互換性はアプリとイメージによって異なります。

[作業キュー](Documentation/WorkQueue.md)に問題とテスト結果を記録しています。ホスト側の変更には[macOS UIコントリビューションガイド](Documentation/macOS-27-UI-Guidelines.md)が適用されます。[Androidの配布について](Documentation/Releases/Android-Distribution.md)では、Androidリリースとソース資料を説明しています。

## READMEの翻訳

英語版を基準とします。翻訳を更新する際は、機能の状態、測定値、制限事項、参照リンクをこのファイルと一致させてください。上部の言語リンクはREADMEの表示言語を切り替えます。アプリの表示言語は変更しません。
