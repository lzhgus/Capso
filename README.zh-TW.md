<p align="right">
  <a href="README.md">English</a> | <a href="README.zh-CN.md">简体中文</a> | <strong>繁體中文</strong> | <a href="README.ja.md">日本語</a> | <a href="README.ko.md">한국어</a>
</p>

# Capso

**免費、開源的 macOS 截圖與標註工具——同時內建 OCR、美化與非破壞式錄影編輯**

原生的 CleanShot X 替代方案，以 Swift 6.0、SwiftUI 和 Metal 打造，支援 macOS 15.0+。

[![macOS 15+](https://img.shields.io/badge/macOS-15.0%2B-blue)](https://www.apple.com/macos/)
[![Swift 6.0](https://img.shields.io/badge/Swift-6.0-orange)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/lzhgus/Capso?style=social)](https://github.com/lzhgus/Capso/stargazers)

<p align="center">
  <a href="https://www.producthunt.com/products/capso?embed=true&utm_source=badge-top-post-badge&utm_medium=badge&utm_campaign=badge-capso" target="_blank" rel="noopener noreferrer"><img alt="Capso - Free open-source screenshot &amp; screen recorder for Mac | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/top-post-badge.svg?post_id=1120330&theme=light&period=daily&t=1776201173308"></a>
</p>

<p align="center">
  <img src=".github/assets/hero.gif" alt="Capso 示範" width="720">
</p>

<p align="center">
  <a href="https://github.com/lzhgus/Capso/releases/latest"><strong>下載 &rarr;</strong></a> &nbsp;&bull;&nbsp;
  <a href="https://x.com/lzhgus">追蹤 @lzhgus</a> &nbsp;&bull;&nbsp;
  <a href="https://www.awesomemacapp.com/app/capso">官方網站</a> &nbsp;&bull;&nbsp;
  <a href="#功能特色">功能</a> &nbsp;&bull;&nbsp;
  <a href="#從原始碼建置">從原始碼建置</a>
</p>

---

## 下載

從 [**GitHub Releases →**](https://github.com/lzhgus/Capso/releases/latest) 下載最新的 DMG，已完成簽署與公證，打開就能用。

或透過 Homebrew 安裝：

```bash
brew install --cask capso
```

也可以[從原始碼建置](#從原始碼建置)。

> 首次使用時需要授予螢幕錄製、攝影機和麥克風權限，App 會自動顯示提示引導你完成。

> **作者的其他 App：**[MacQuit](https://www.awesomemacapp.com/app/macquit)，在選單列結束、強制結束和管理執行中的 Mac App；[拾光 Shiguang](https://shiguang.lzhgus.com/zh/)，照片瀏覽與壓縮工具，大幅縮小照片檔案，畫質看不出差別；[Daydreamer](https://www.awesomemacapp.com/app/daydreamer)，開源的 macOS 護眼休息與專注工具，提醒你移開視線並柔化螢幕。[MacWard](https://macward.lzhgus.com/zh/) 是一款開源 App，讓你瞭解 AI 程式開發工具能在你的 Mac 上做什麼。所有 App 請見 [Awesome Mac App](https://www.awesomemacapp.com/)。

---

## 贊助商

<p align="center">
  <a href="https://www.infistar.cc/register?aff=XSJXPGN2&ref_source=link">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset=".github/assets/sponsors/infistar-dark.png" />
      <img src=".github/assets/sponsors/infistar-light.png" alt="Infistar.cc (贊助)" />
    </picture>
  </a>
  <br />
  <sub>贊助</sub>
</p>

---

## 為什麼要做這個？

市面上好用的 macOS 截圖工具都要付費，CleanShot X 賣 $29，Cap (cap.so) 要 $58。它們確實做得很好，但我們認為截圖、錄影這類基本功能，不該被擋在付費牆後面。

所以我們做了 Capso：一個功能完整的免費替代方案，完全開源。底層的 CaptureKit、AnnotationKit、OCRKit 等模組都是獨立的 SPM 套件，你可以直接用在自己的專案裡。

Capso 是我們送給 macOS 社群的禮物，也希望它能成為現代 Swift 6 模組化 App 的參考。

歡迎大家試用、提 issue、貢獻程式碼，一起把它做得更好！

---

## 功能特色

### All-in-One 全能擷取
- **統一的單一面板截圖 HUD**：依螢幕寬度調整的浮動工具列（12 種工具 + 固定的情境屬性列），一站切換區域、全螢幕、視窗、捲動、計時器、OCR 或錄影
- **13×13 像素放大鏡與即時取色**：選取過程中即時顯示最近鄰放大網格與 sRGB HEX / RGB 色值（`Tab` 切換格式，`⌘C` 拷貝色值）
- **像素級微調選取範圍**：拖移或用方向鍵微調（`1pt` / `⇧` `10pt`），快速切換長寬比與固定尺寸預設組（自由、1:1、4:3、16:9、自訂），並可單次開關美化
- **原地標註**：直接在凍結的選取範圍上加入箭頭（4 種樣式）、形狀、文字、螢光筆、局部放大鏡和像素化，完成後直接儲存或拷貝

### 截圖
- **區域截圖**：拖移選取，即時顯示尺寸與像素放大鏡；按 **R** 鍵循環切換長寬比與固定尺寸預設組
- **全螢幕與視窗截圖**：一鍵擷取全螢幕，或智慧吸附單一視窗
- **捲動截圖**：將長網頁、聊天記錄和文件拼接成一張完整長圖
- **快速存取**：浮動預覽視窗，支援拷貝、儲存、標註、OCR、翻譯、雲端分享、釘選與直接拖放

### 標註編輯器與自動遮蔽
- **12 種專業標註工具**：選取、箭頭（標準 / 實心 / 雙向 / 漸細）、直線、矩形、橢圓、文字、螢光筆、隱私遮蔽（像素化 / 模糊 / 純色）、編號、自由畫筆、聚光燈與**圓形局部放大鏡（`M`，`1.5×–4×`，保證不會洩漏已遮蔽的內容）**
- **裝置端自動遮蔽個資（Auto-Redact PII）**：以本機 Apple Vision 自動辨識電子郵件、電話號碼、銀行卡號、API Key / JWT 與 IP 位址，一鍵遮蔽，並可一步還原
- **精細控制**：選取標註後可用方向鍵進行像素級微調（`1pt` / `⇧` `10pt`），支援樣式預設組、裁切、還原 / 重做與原地編輯
- **截圖美化（Beautify）**：純色、6 組精選漸層、Liquid Glass、多種畫布比例、自動平衡邊距（Auto Balance）、內距、圓角與柔和陰影

### OCR 文字與 QR Code 辨識
- **即時 OCR**：框選區域後，直接將辨識出的文字拷貝到剪貼簿
- **視覺化 OCR**：醒目標示辨識到的文字區域，點一下即可拷貝單一文字區塊
- **原生 QR Code 辨識**：即時與視覺化 OCR 都會自動辨識 QR Code，一鍵打開連結或拷貝內容

### 截圖翻譯
- **擷取並翻譯**：選取任意螢幕區域，先以 OCR 擷取文字，再用系統翻譯顯示結果
- **彈性的語言控制**：在結果卡片中切換目標語言、將卡片釘選在其他視窗上方，也可以直接從快速存取翻譯

### 截圖歷史記錄
- **持續保存的記錄**：在同一個視窗中瀏覽截圖、GIF 和錄影
- **內建快速動作**：支援篩選、拷貝、儲存、在 Finder 中顯示、刪除
- **保留期限控制**：可自動儲存歷史記錄，並設定保留時間

### 釘選到螢幕與更多
- **釘選到螢幕**：讓截圖以置頂視窗浮動顯示，支援鎖定和點按穿透模式
- **全域快速鍵**：所有動作都可以自訂快速鍵
- **偏好設定**：完整的設定面板，採用 Apple Liquid Glass 風格
- **多語言支援**：英文、簡體中文、繁體中文、日文、韓文、德文、法文、西班牙文、義大利文、巴西葡萄牙文、俄文、土耳其文

### 內建錄影與非破壞式後製編輯器
- **影片（MP4 / HEVC）與 GIF 錄製**：支援系統音訊 + 麥克風同步錄製、倒數計時、暫停 / 重錄，以及可重複編輯的 `.capso` 非破壞式專案套件
- **Metal GPU 動態模糊與向量游標**：4 段 Metal 動態模糊（關閉 / 輕微 / 適中 / 強烈）、9 種高解析度向量游標、游標大小縮放（`0.5×–2.5×`）與游標平滑化
- **獨立攝影機軌道**：錄製為獨立的 `camera.mov` 影音串流，之後可隨時調整形狀（圓形 / 圓角矩形 / 方形）、位置、大小與**縮放時自動縮小（Shrink on Zoom）**，錄製中也可以點一下切換為全螢幕展示
- **四軌非破壞式時間軸**：剪輯（Cut）、智慧縮放（Zoom）、隱私模糊（Blur，縮放期間緊密跟隨、不外洩）以及**維持音高的變速片段（`0.25×–8×`，支援局部靜音）**
- **音訊工作室**：時間軸置中的音訊波形、一鍵**自動剪除靜音（Cut Silences）**與**響度正規化（Normalize Audio，-18 dBFS + 防削波限幅器）**
- **非破壞式按鍵軌與影片字幕**：後製時可自由開關按鍵顯示（可只顯示快速鍵，並調整位置 / 大小 / 外觀）；支援以 Apple 裝置端語音辨識自動產生字幕，或匯入 / 匯出 SRT/VTT，提供 Pill / Outline / Light 燒錄樣式，並自動避開按鍵膠囊
- **多種畫布比例與背景**：支援 `Auto`、`16:9`、`4:3`、`1:1`、`4:5`、`9:16`，內建 6 組精選漸層、Liquid Glass、柔和陰影與單次處理的快速匯出

### 雲端分享（選用）
- **自備儲存空間** — 讓 Capso 上傳到你自己的 Cloudflare R2、AWS S3、騰訊雲 COS 或阿里雲 OSS 儲存貯體，我們不經營任何代管服務
- **一鍵上傳** — 截圖後點一下快速存取中的雲端圖示，在標註編輯器或 All-in-One 裡按 **⌘U** 上傳標註後的影像，或用 **⌥⇧0** 快速鍵一步完成「截圖並分享」
- **整合歷史記錄** — 在歷史記錄視窗中可以上傳舊截圖，或一鍵拷貝任何分享過的連結
- **設定精靈** — 偏好設定 → 雲端分享，約 5 分鐘完成設定，內建「測試連線」和「重設設定」
- **專案零成本** — 檔案歸你，儲存空間歸你，帳單也歸你（R2 提供 10 GB 免費額度 + 免輸出流量費）

<p align="center">
  <img src=".github/assets/all-in-one.jpg" alt="All-in-One 全能擷取 HUD" width="720"><br>
  <em>統一的單一面板 All-in-One 截圖 HUD：框選、原地標註、放大鏡與隱私遮蔽一次完成</em>
</p>

<p align="center">
  <img src=".github/assets/magnifier.jpg" alt="13×13 像素放大鏡與取色" width="720"><br>
  <em>選取時的 13×13 像素放大鏡與即時 sRGB HEX / RGB 取色器</em>
</p>

<p align="center">
  <img src=".github/assets/annotation.jpeg" alt="標註編輯器" width="720"><br>
  <em>原地與完整標註編輯器：漸細箭頭、2× 圓形局部放大鏡、形狀與編號</em>
</p>

<p align="center">
  <img src=".github/assets/auto-redact.jpg" alt="裝置端自動遮蔽 Auto-Redact" width="720"><br>
  <em>裝置端自動遮蔽（Auto-Redact）：以本機 Apple Vision 自動辨識並遮蔽電子郵件與敏感資訊</em>
</p>

<p align="center">
  <img src=".github/assets/beautify.jpeg" alt="截圖美化" width="720"><br>
  <em>截圖美化：精選漸層、Liquid Glass、圓角與柔和陰影，截完即可分享</em>
</p>

<p align="center">
  <img src=".github/assets/ocr.jpg" alt="OCR 文字辨識" width="720"><br>
  <em>本機 OCR 與 QR Code 辨識：框選任意螢幕區域即可直接拷貝文字</em>
</p>

<p align="center">
  <img src=".github/assets/quick-access.jpg" alt="Quick Access 快速存取浮動視窗" width="720"><br>
  <em>快速存取浮動預覽：一鍵拷貝、儲存、標註、OCR、釘選，或直接拖到任何 App</em>
</p>

<p align="center">
  <img src=".github/assets/pin.jpg" alt="釘選到螢幕" width="720"><br>
  <em>釘選到螢幕（Pin to Screen）：置頂的參考浮動視窗，支援點按穿透的鎖定模式</em>
</p>

<p align="center">
  <img src=".github/assets/recording-editor.jpg" alt="內建非破壞式錄影後製編輯器" width="720"><br>
  <em>加分項目：內建錄影與非破壞式四軌影片編輯器（剪輯 / 縮放 / 模糊 / 變速 / 音訊 / 字幕）</em>
</p>

## 功能比較

| | CleanShot X | Shottr | Cap (cap.so) | **Capso** |
|---|---|---|---|---|
| 截圖與捲動長圖 | 完整 | 完整 | 基本 | **完整** |
| All-in-One HUD 與 13×13 放大鏡 | 有 | 僅放大鏡 | 無 | **完整** |
| 標註與 2× 局部放大鏡 | 進階 | 進階 | 基本 | **進階（12 種工具 + 放大鏡）** |
| 裝置端自動遮蔽與 QR Code OCR | 手動 | OCR + QR Code | 無 | **有（裝置端 Apple Vision）** |
| 釘選到螢幕與截圖美化 | 有 | 僅釘選 | 僅美化 | **完整** |
| 內建錄影 | 影片 + GIF | 無 | 影片 + GIF | **影片 + GIF** |
| 非破壞式錄影後製編輯器 | 基本修剪 | 無 | 有 | **完整（動態模糊 / 縮放 / 變速 / 字幕）** |
| 獨立攝影機軌道 | 僅疊加層 | 無 | 有 | **有（縮放時自動縮小）** |
| 原生 Swift | 是 | 是 | 否（Tauri） | **是（Swift 6 + Metal）** |
| 開源 | 否 | 否 | 部分 | **是（MIT）** |
| 價格 | $29 | $8 | $58 | **免費** |

---

## 從原始碼建置

**環境需求：** Xcode 16+、macOS 15.0+、[XcodeGen](https://github.com/yonaskolb/XcodeGen)

```bash
# 安裝 XcodeGen
brew install xcodegen

# 複製儲存庫並建置
git clone https://github.com/lzhgus/Capso.git
cd Capso
xcodegen generate
open Capso.xcodeproj
# 在 Xcode 中按 Cmd+R 執行
```

也可以透過命令列建置：

```bash
xcodegen generate
xcodebuild -project Capso.xcodeproj -scheme Capso -configuration Release build
```

---

## 架構

Capso 採用模組化的 SPM 架構。App 本身是一層很薄的 SwiftUI + AppKit 外殼，核心功能分布在 12 個獨立套件中。

```
Capso/
├── App/                     # 主 App（薄外殼）
│   ├── CapsoApp.swift       # @main 進入點
│   ├── MenuBar/             # 選單列
│   ├── Capture/             # 截圖、All-in-One HUD、釘選到螢幕
│   ├── Recording/           # 錄影
│   ├── Editor/              # 錄影編輯器、時間軸、預覽、匯出 UI
│   ├── Camera/              # 攝影機子母畫面
│   ├── AnnotationEditor/    # 標註編輯器、原地標註 + 美化
│   ├── OCR/                 # 文字辨識
│   ├── Translation/         # 截圖翻譯流程與結果卡片
│   ├── History/             # 截圖歷史記錄視窗
│   ├── QuickAccess/         # 快速存取浮動視窗
│   └── Preferences/         # 設定
├── Packages/
│   ├── SharedKit/           # 設定、權限、工具類別
│   ├── CaptureKit/          # ScreenCaptureKit 封裝
│   ├── RecordingKit/        # 錄影引擎
│   ├── CameraKit/           # AVFoundation 攝影機
│   ├── AnnotationKit/       # 繪圖／標註系統
│   ├── OCRKit/              # Vision 框架 OCR
│   ├── ExportKit/           # 影片/GIF 匯出 + 錄影編輯器合成匯出
│   ├── EffectsKit/          # 游標遙測、點按醒目標示、特效
│   ├── EditorKit/           # 錄影編輯器模型、合成器、縮放/游標邏輯
│   ├── HistoryKit/          # 持續保存的截圖/錄影歷史記錄
│   ├── ShareKit/            # 雲端分享目的地與上傳
│   └── TranslationKit/      # 以 OCR 為基礎的翻譯服務模型
└── project.yml              # XcodeGen 專案定義
```

每個套件都可以獨立測試：

```bash
swift test --package-path Packages/SharedKit
swift test --package-path Packages/AnnotationKit
# ...
```

這種模組化設計讓你可以把 `CaptureKit` 或 `AnnotationKit` 單獨嵌入自己的 App，不需要依賴整個 Capso。這是 Electron 和 Tauri 方案做不到的。

---

## 開發藍圖

- 尺規、圖片疊加等更多標註工具
- 文字標註支援 Emoji 和自訂字體
- Raycast / Apple 捷徑整合
- 支援更多 S3 相容的雲端儲存服務（例如 Backblaze B2）

前往 [Issues](https://github.com/lzhgus/Capso/issues) 了解目前進度，或到 [GitHub Releases](https://github.com/lzhgus/Capso/releases) 查看版本記錄。非常歡迎 PR 和建議！

---

## 參與貢獻

請參閱 [CONTRIBUTING.md](CONTRIBUTING.md)。

不論是修正錯字還是貢獻新功能，我們都非常歡迎。有任何想法，開個 issue 聊聊就好。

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

## 授權條款

Capso 採用 [MIT 授權條款](LICENSE)。

---

## 支持我們

- [回報 Bug](https://github.com/lzhgus/Capso/issues/new?template=bug_report.yml)
- [功能建議](https://github.com/lzhgus/Capso/issues/new?template=feature_request.yml)
- [在 X 上追蹤 @lzhgus](https://x.com/lzhgus)，掌握版本更新、開發幕後和更多 macOS 工具

如果 Capso 幫你省下了時間，一點小小的支持就能讓它持續進步 — 更多細節，更多功能，更少 Bug。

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
  由 Capso 專案公開打造。
</p>

<p align="center">
  <sub>作者的其他 Mac App： <a href="https://www.awesomemacapp.com/app/macquit">MacQuit</a> · <a href="https://shiguang.lzhgus.com/zh/">拾光 Shiguang</a> · <a href="https://www.awesomemacapp.com/app/daydreamer">Daydreamer</a> · <a href="https://macward.lzhgus.com/zh/">MacWard</a> · <a href="https://www.awesomemacapp.com/">Awesome Mac App</a></sub>
</p>
