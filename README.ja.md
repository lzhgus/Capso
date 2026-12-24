<p align="right">
  <a href="README.md">English</a> | <a href="README.zh-CN.md">简体中文</a> | <a href="README.zh-TW.md">繁體中文</a> | <strong>日本語</strong> | <a href="README.ko.md">한국어</a>
</p>

# Capso

**macOS 向けの無料・オープンソースなスクリーンショット＆注釈ツール——OCR・美化・非破壊画面録画も内蔵**

Swift 6.0、SwiftUI、Metal で構築されたネイティブな CleanShot X 代替アプリです。macOS 15.0 以降に対応しています。

[![macOS 15+](https://img.shields.io/badge/macOS-15.0%2B-blue)](https://www.apple.com/macos/)
[![Swift 6.0](https://img.shields.io/badge/Swift-6.0-orange)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/lzhgus/Capso?style=social)](https://github.com/lzhgus/Capso/stargazers)

<p align="center">
  <a href="https://www.producthunt.com/products/capso?embed=true&utm_source=badge-top-post-badge&utm_medium=badge&utm_campaign=badge-capso" target="_blank" rel="noopener noreferrer"><img alt="Capso - Free open-source screenshot &amp; screen recorder for Mac | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/top-post-badge.svg?post_id=1120330&theme=light&period=daily&t=1776201173308"></a>
</p>

<p align="center">
  <img src=".github/assets/hero.gif" alt="Capso デモ" width="720">
</p>

<p align="center">
  <a href="https://github.com/lzhgus/Capso/releases/latest"><strong>ダウンロード &rarr;</strong></a> &nbsp;&bull;&nbsp;
  <a href="https://x.com/lzhgus">@lzhgus をフォロー</a> &nbsp;&bull;&nbsp;
  <a href="#機能">機能</a> &nbsp;&bull;&nbsp;
  <a href="#ソースからビルド">ソースからビルド</a>
</p>

---

## ダウンロード

[**GitHub Releases →**](https://github.com/lzhgus/Capso/releases/latest) から、署名・公証済みの最新 DMG を入手できます。

Homebrew でもインストールできます。

```bash
brew install --cask capso
```

または [ソースからビルド](#ソースからビルド) してください。

> 初回利用時に、画面収録・カメラ・マイクの権限が必要です。アプリが案内を表示します。

> **作者のその他のアプリ：** [MacQuit](https://lzhgus.com/app/macquit) は、実行中の Mac アプリの終了・強制終了・管理をメニューバーから行えるアプリです。[Shiguang 拾光](https://shiguang.lzhgus.com/) は、見た目を変えずに写真の容量を減らせるフォトビューアです。[Daydreamer](https://lzhgus.com/app/daydreamer) は、目の休憩と集中をサポートするオープンソースの macOS アプリです。すべてのアプリは [lzhgus.com](https://lzhgus.com/) でご覧いただけます。

---

## なぜオープンソースなのか

macOS のスクリーンショットツールで実用的なものはたいてい有料です。CleanShot X は $29、Cap (cap.so) は $58。どちらも素晴らしいアプリですが、日常的な生産性機能が課金前提である必要はないと考えました。

Capso はその答えです。**完全にネイティブで、機能が充実した無料の代替アプリ**であり、オープンに開発されています。CaptureKit、AnnotationKit、OCRKit などの基盤機能は独立した SPM パッケージとして分割されているため、自分のアプリに組み込むこともできます。

Capso は macOS コミュニティへの還元であり、Swift 6 ベースのモダンでモジュール化されたアプリの実例でもあります。

---

## 機能

### スマートスクリーンショットと画面収録
- 新規インストール時のグローバルショートカットは、スクリーンショットの **⌥⇧1** と画面収録の **⌥⇧2** です。アップデート時は既存の設定を引き継ぎます。
- ウィンドウをクリックするか、ドラッグで範囲を指定します。**F** でポインタのある画面全体を選べます。スクリーンショットでは「縦長キャプチャ」から同じ範囲でスクロールや字幕の連結を開始できます。
- **13×13 ピクセル拡大鏡＆ライブカラーピッカー** — 選択中にリアルタイムで sRGB HEX / RGB を表示（`Tab` で形式切替、`⌘C` でコピー）
- **ピクセル単位の選択微調整** — ドラッグや矢印キー（`1pt` / `⇧` `10pt`）で微調整、アスペクト比・固定サイズプリセットやセッション単位の美化切替に対応
- **インライン注釈** — 確定前に矢印（4 スタイル）、図形、テキスト、ハイライト、拡大鏡、ピクセル化を直接追加

### スクリーンショット
- **範囲キャプチャ** — ドラッグ中にサイズとピクセル拡大鏡をリアルタイム表示。**R** キーで 1:1、16:9、1920 × 1080 pt、カスタムの各プリセットを切り替え
- **フルスクリーン＆ウィンドウキャプチャ** — ワンクリックで画面全体またはウィンドウを取得
- **スクロールキャプチャ** — 長い Web ページ、チャット、ドキュメントを 1 枚の画像に結合
- **字幕の連結キャプチャ** — 画面の範囲または動画ファイルを選び、先頭フレームの下に字幕の画像を追加。手動追加とデバイス上の OCR による自動認識を切り替え、並べ替えや削除をして PNG に保存
- **Quick Access** — コピー・保存・注釈・OCR・翻訳・クラウド共有・ピン留め・ドラッグ送信に対応

### 注釈エディタ＆自動伏せ字
- **12 種のツール** — 選択、矢印（4 スタイル）、直線、矩形、楕円、テキスト、ハイライター、伏せ字（ピクセル化 / ぼかし / 単色）、カウンター、フリーハンド、スポットライト、**円形拡大鏡（`M`、`1.5×–4×`、伏せ字は決して露出しない設計）**
- **オンデバイス PII 自動伏せ字（Auto-Redact）** — Apple Vision がメール・電話番号・カード番号・API キー/JWT・IP を自動検出し、ワンクリックで一括マスキング（1 ステップで取り消し可能）
- **精密編集＆美化** — 矢印キーでの微調整（`1pt` / `⇧` `10pt`）、スタイルプリセット、クロップ、6 種のグラデーション、Liquid Glass、Auto Balance に対応

### 画面録画

<p align="center">
  <img src=".github/assets/smart-capture/recording.png" alt="スマート画面収録の設定画面。MP4、元のサイズ、30 fps、直接保存を選択" width="468">
</p>

- 収録前に **MP4**（元のサイズ、4K、1080p、720p）または **GIF**（長辺 1920、1080、720 px、音声なし）とフレームレートを選択。収録後はプレビュー、直接保存、エディタのいずれかを選べます。
- **Webcam PiP** — 4 つの形状（円、正方形、縦長、横長）、ドラッグでリサイズ、角へスナップ
- **カメラプレゼンテーションモード** — PiP をクリックして全画面表示、もう一度クリックで元に戻る
- **システム音声 + マイク** の同時録音
- **録画コントロール** — 一時停止、停止、再開、削除、タイマー
- **クリップボードへ自動コピー** — 完了した録画を MP4 または GIF ファイルとして書き出し、すぐにペースト可能
- **カウントダウンオーバーレイ** — 録画開始前の 3-2-1 カウントダウン
- **書き出し品質プリセット** — Maximum / Social / Web
- **録画エディタ** — トリム、ズーム提案、カーソルスムージング、背景スタイル、MP4/GIF 書き出しを 1 つのフローで完結
- **ライブ合成プレビュー** — 書き出し前にズーム、カーソル、背景の変更結果を確認可能

### OCR＆QR コード認識
- **編集できる OCR** — 画面の一部を選択するか、スクリーンショットを開いて、元の画像と見比べながらテキストを修正できます。
- **必要な部分をコピー** — ⌘C で選択範囲を、⌘↩ で編集後の全文をコピーします。⌘↩ と Esc はどちらもウインドウを閉じますが、Esc ではコピーしません。
- **QR コードとリンク** — QR コードの内容もエディタに表示されます。リンク検出を有効にすると、テキストや QR コードの URL をエディタの下から開けます。

### 翻訳
- **Capture & Translate** — 任意の画面範囲を選択し、OCR で文字を抽出して、翻訳結果をフローティングカードに表示
- **柔軟な言語設定** — 結果カードから翻訳先言語を変更し、カードを他のウィンドウの上に固定できます。Quick Access から直接翻訳することもできます

### Pin to Screen＆その他
- **Pin to Screen** — スクリーンショットを常に前面のウィンドウとして固定表示し、ロック/クリック透過にも対応
- **グローバルショートカット** — すべての操作を自由に設定可能
- **環境設定** — Apple Liquid Glass スタイルの包括的な設定画面
- **ローカライズ** — 英語、簡体字中国語、繁体字中国語、日本語、韓国語、ドイツ語、フランス語、スペイン語、イタリア語、ブラジルポルトガル語、ロシア語、トルコ語

### 内蔵の画面録画＆非破壊ビデオエディタ
- **動画（MP4 / HEVC）・GIF 録画** — システム音声＋マイク録音、カウントダウン、一時停止/再開、再利用可能な `.capso` プロジェクトバンドル
- **Metal GPU モーションブラー＆ベクターカーソル** — 4 段階の Metal モーションブラー、9 種の鮮明なベクターカーソル、サイズ調整（`0.5×–2.5×`）、カーソルスムージング
- **独立カメラトラック** — 独立した `camera.mov` として収録し、録画後に形状・位置・サイズ・**ズーム時自動縮小（Shrink on Zoom）**を変更可能
- **4 レーン非破壊タイムライン** — カット、ズーム、プライバシーぼかし（ズーム中も正確に追従）、音程を保つ**速度変更セグメント（`0.25×–8×`）**
- **オーディオスタジオ** — 音声波形表示、ワンクリック**無音カット（Cut Silences）**、クリッピング防止リミッター付き**ラウドネス正規化（Normalize Audio）**
- **非破壊キーストローク＆字幕** — 録画後にショートカット表示を編集可能。オンデバイス Apple Speech による自動字幕生成、SRT/VTT インポート/エクスポート、キー表示を避けて描画する焼き込み字幕（Pill / Outline / Light）
- **マルチアスペクト比＆背景** — `Auto` / `16:9` / `4:3` / `1:1` / `4:5` / `9:16`、6 種のグラデーション、Liquid Glass、ソフトシャドウ、シングルパス書き出し

### クラウド共有（オプション）
- **自前のストレージ** — あなた自身の Cloudflare R2、AWS S3、Tencent Cloud COS、Alibaba Cloud OSS バケットに Capso からアップロードします。私たちはホスティングサービスを運営しません
- **ワンクリックでアップロード** — 設定後に「その他 → クラウドにアップロード」を選ぶか、Quick Access のクラウドアイコンをクリック、または注釈エディタやインライン注釈バーで **⌘U** を押して注釈付き画像をアップロードします
- **セットアップウィザード** — 環境設定 → クラウド共有で、約 5 分で設定完了。「接続テスト」と「リセット」も対応
- **プロジェクトコストゼロ** — ファイル・ストレージ・料金、すべてあなたのもの（R2 は 10 GB 無料 + エグレス料金ゼロ）

<p align="center">
  <img src=".github/assets/all-in-one.jpg" alt="オールインワンキャプチャ HUD" width="720"><br>
  <em>統合オールインワン HUD — 選択・注釈・拡大鏡・伏せ字を保存前に 1 パネルで完結</em>
</p>

<p align="center">
  <img src=".github/assets/magnifier.jpg" alt="13×13 ピクセル拡大鏡＆カラーピッカー" width="720"><br>
  <em>選択中の 13×13 ピクセル拡大鏡とライブ sRGB HEX / RGB カラーピッカー</em>
</p>

<p align="center">
  <img src=".github/assets/annotation.jpeg" alt="注釈エディタ" width="720"><br>
  <em>注釈エディタ — テーパード矢印、2× 円形拡大鏡、図形、番号カウンター</em>
</p>

<p align="center">
  <img src=".github/assets/auto-redact.jpg" alt="オンデバイス PII 自動伏せ字" width="720"><br>
  <em>ワンクリック PII 自動伏せ字 — Apple Vision がメールや機密情報をローカルで検出・保護</em>
</p>

<p align="center">
  <img src=".github/assets/beautify.jpeg" alt="スクリーンショット美化" width="720"><br>
  <em>スクリーンショット美化 — グラデーション、Liquid Glass、角丸、ソフトシャドウ</em>
</p>

<p align="center">
  <img src=".github/assets/ocr.png" alt="元の画像、編集可能なテキスト、QR コードのリンクを表示する OCR ウインドウ" width="720"><br>
  <em>デバイス上で文字や QR コードを認識し、元の画像と見比べて修正してからコピー</em>
</p>

<p align="center">
  <img src=".github/assets/quick-access.jpg" alt="Quick Access プレビュー" width="720"><br>
  <em>Quick Access フローティングプレビュー — コピー・保存・注釈・OCR・ピン留め・ドラッグ共有</em>
</p>

<p align="center">
  <img src=".github/assets/pin.jpg" alt="Pin to Screen" width="720"><br>
  <em>Pin to Screen — 常に前面表示の参考ウィンドウ（クリック透過ロック対応）</em>
</p>

<p align="center">
  <img src=".github/assets/recording-editor.jpg" alt="内蔵の非破壊録画エディタ" width="720"><br>
  <em>ボーナス機能：画面録画＆非破壊 4 レーン動画エディタ（カット・ズーム・ぼかし・速度・音声・字幕）</em>
</p>

## 比較

| | CleanShot X | Shottr | [Cap (cap.so)](https://cap.so) | **Capso** |
|---|---|---|---|---|
| スクリーンショット＆スクロール | Full | Full | Basic | **Full** |
| オールインワン HUD＆13×13 拡大鏡 | Yes | 拡大鏡のみ | No | **Yes** |
| 注釈＆2× 拡大鏡 | Advanced | Advanced | Basic | **Advanced（12 ツール＋拡大鏡）** |
| PII 自動伏せ字＆QR OCR | 手動 | OCR + QR | No | **Yes（オンデバイス Vision）** |
| Pin to Screen＆美化 | Yes | Pin のみ | 美化のみ | **Yes** |
| 内蔵画面録画 | Video + GIF | No | Video + GIF | **Video + GIF** |
| 非破壊ビデオエディタ | 基本トリム | No | Yes | **Full（モーションブラー・ズーム・速度・字幕）** |
| 独立カメラトラック | オーバーレイのみ | No | Yes | **Yes（Shrink on Zoom）** |
| ネイティブ Swift | Yes | Yes | No (Tauri) | **Yes (Swift 6 + Metal)** |
| オープンソース | No | No | Partial | **Yes (MIT)** |
| 価格 | $29 | $8 | $58 | **Free** |

Capso は独立したプロジェクトであり、[Cap (cap.so)](https://cap.so) とは一切関係ありません。

---

## ソースからビルド

**必要環境:** Xcode 16+、macOS 15.0+、[XcodeGen](https://github.com/yonaskolb/XcodeGen)

```bash
# XcodeGen をインストール
brew install xcodegen

# クローンしてビルド
git clone https://github.com/lzhgus/Capso.git
cd Capso
xcodegen generate
open Capso.xcodeproj
# Xcode で Cmd+R
```

コマンドラインからビルドすることもできます。

```bash
xcodegen generate
xcodebuild -project Capso.xcodeproj -scheme Capso -configuration Release build
```

---

## アーキテクチャ

Capso はモジュール化された SPM（Swift Package Manager）構成を採用しています。アプリ本体は薄い SwiftUI + AppKit シェルで、主要機能は 11 個の独立したパッケージに分かれています。

```
Capso/
├── App/                     # メインアプリ（薄いシェル）
│   ├── CapsoApp.swift       # @main エントリポイント
│   ├── MenuBar/             # メニューバーコントローラ
│   ├── Capture/             # キャプチャオーバーレイ、オールインワン HUD、ピン留めスクリーンショット
│   ├── SubtitleCapture/     # 手動・自動字幕キャプチャパネルとビュー
│   ├── Recording/           # 録画コーディネータ、コントロール、ツールバー
│   ├── Editor/              # 録画エディタ、タイムライン、プレビュー、書き出し UI
│   ├── Camera/              # Webcam PiP ウィンドウ
│   ├── AnnotationEditor/    # 注釈エディタ、インライン注釈 + 美化
│   ├── OCR/                 # OCR コーディネータ、編集ウインドウ、トースト
│   ├── Translation/         # キャプチャ翻訳フローと結果カード
│   ├── QuickAccess/         # フローティングプレビュー
│   ├── Preferences/         # 設定ウィンドウ
│   └── Support/             # アプリ共通ヘルパー（ショートカット、ウィンドウドラッグ、ローカライズエラー）
├── Packages/
│   ├── SharedKit/           # 設定、権限、ユーティリティ
│   ├── CaptureKit/          # ScreenCaptureKit ラッパー
│   ├── RecordingKit/        # 画面録画エンジン
│   ├── CameraKit/           # AVFoundation ベースのカメラキャプチャ
│   ├── AnnotationKit/       # 描画 / 注釈システム
│   ├── OCRKit/              # Vision ベースの OCR
│   ├── ExportKit/           # 動画 / GIF 書き出し + 録画エディタの合成書き出し
│   ├── EffectsKit/          # カーソルテレメトリ、クリックハイライト、エフェクト
│   ├── EditorKit/           # 録画エディタのモデル、コンポジタ、ズーム/カーソル処理
│   ├── ShareKit/            # クラウド共有の送信先とアップロード
│   └── TranslationKit/      # OCR ベースの翻訳サービスモデル
└── project.yml              # XcodeGen プロジェクト定義
```

各パッケージは個別にテストできます。

```bash
swift test --package-path Packages/SharedKit
swift test --package-path Packages/AnnotationKit
# など
```

このパッケージ分割により、たとえば `CaptureKit` や `AnnotationKit` だけを自分のアプリに組み込むこともできます。Electron や Tauri ベースの代替製品では難しい構成です。

---

## ロードマップ

- 定規、画像オーバーレイなどの注釈ツール
- テキスト注釈での絵文字・カスタムフォント対応
- Raycast / Shortcuts 連携
- 追加の S3 互換クラウド共有プロバイダー（Backblaze B2 など）

[オープン中の Issue](https://github.com/lzhgus/Capso/issues) で現在の優先事項を、[GitHub Releases](https://github.com/lzhgus/Capso/releases) でリリース履歴を確認できます。コントリビューション歓迎です。

---

## コントリビュート

開発環境やガイドラインについては [CONTRIBUTING.md](CONTRIBUTING.md) を参照してください。

---

## Star History

<a href="https://www.star-history.com/#lzhgus/Capso&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=lzhgus/Capso&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=lzhgus/Capso&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=lzhgus/Capso&type=Date" />
  </picture>
</a>

---

## ライセンス

Capso は [MIT ライセンス](LICENSE) のもとで提供されています。

---

## サポート

- [バグを報告する](https://github.com/lzhgus/Capso/issues/new?template=bug_report.yml)
- [機能を提案する](https://github.com/lzhgus/Capso/issues/new?template=feature_request.yml)
- [X で @lzhgus をフォロー](https://x.com/lzhgus)して、リリース情報、開発の裏側、ほかの macOS ツールをチェック

Capso が作業時間を節約できたなら、ちょっとしたご支援が開発の糧になります。磨きをかけるほど、機能が増えるほど、バグが減るほどに。

<p align="center">
  <a href="https://x.com/lzhgus">
    <img src="https://img.shields.io/badge/Follow-@lzhgus-000000?style=for-the-badge&logo=x&logoColor=white" alt="Follow @lzhgus on X" />
  </a>
  &nbsp;
  <a href="https://github.com/sponsors/lzhgus">
    <img src="https://img.shields.io/badge/GitHub%20Sponsors-EA4AAA?style=for-the-badge&logo=githubsponsors&logoColor=white" alt="Sponsor on GitHub" />
  </a>
  &nbsp;
  <a href="https://buymeacoffee.com/lzhgus">
    <img src="https://img.shields.io/badge/Buy%20Me%20a%20Coffee-FFDD00?style=for-the-badge&logo=buymeacoffee&logoColor=black" alt="Buy Me a Coffee" />
  </a>
</p>

<p align="center">
  Capso プロジェクトとしてオープンに開発されています。
</p>

<p align="center">
  <sub>作者のその他の Mac アプリ： <a href="https://lzhgus.com/app/macquit">MacQuit</a> · <a href="https://shiguang.lzhgus.com/">Shiguang 拾光</a> · <a href="https://lzhgus.com/app/daydreamer">Daydreamer</a> · <a href="https://lzhgus.com/">lzhgus.com</a></sub>
</p>
