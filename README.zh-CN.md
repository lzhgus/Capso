<p align="right">
  <a href="README.md">English</a> | <strong>简体中文</strong> | <a href="README.zh-TW.md">繁體中文</a> | <a href="README.ja.md">日本語</a> | <a href="README.ko.md">한국어</a>
</p>

# Capso

**免费、开源的 macOS 截图与标注工具——同时内置 OCR、美化与无损录屏编辑**

原生的 CleanShot X 替代品，基于 Swift 6.0、SwiftUI 和 Metal 构建，支持 macOS 15.0+。

[![macOS 15+](https://img.shields.io/badge/macOS-15.0%2B-blue)](https://www.apple.com/macos/)
[![Swift 6.0](https://img.shields.io/badge/Swift-6.0-orange)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/lzhgus/Capso?style=social)](https://github.com/lzhgus/Capso/stargazers)

<p align="center">
  <a href="https://www.producthunt.com/products/capso?embed=true&utm_source=badge-top-post-badge&utm_medium=badge&utm_campaign=badge-capso" target="_blank" rel="noopener noreferrer"><img alt="Capso - Free open-source screenshot &amp; screen recorder for Mac | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/top-post-badge.svg?post_id=1120330&theme=light&period=daily&t=1776201173308"></a>
</p>

<p align="center">
  <img src=".github/assets/hero.gif" alt="Capso 演示" width="720">
</p>

<p align="center">
  <a href="https://github.com/lzhgus/Capso/releases/latest"><strong>下载 &rarr;</strong></a> &nbsp;&bull;&nbsp;
  <a href="https://x.com/lzhgus">关注 @lzhgus</a> &nbsp;&bull;&nbsp;
  <a href="https://www.awesomemacapp.com/app/capso">官网</a> &nbsp;&bull;&nbsp;
  <a href="#功能特性">功能</a> &nbsp;&bull;&nbsp;
  <a href="#从源码构建">源码构建</a>
</p>

---

## 下载

从 [**GitHub Releases →**](https://github.com/lzhgus/Capso/releases/latest) 下载最新的签名公证版 DMG，开箱即用。

或通过 Homebrew 安装：

```bash
brew install --cask capso
```

也可以[从源码构建](#从源码构建)。

> 首次使用时需要授予屏幕录制、摄像头和麦克风权限，App 会自动弹窗引导。

> **作者的其他应用：**[MacQuit](https://www.awesomemacapp.com/app/macquit)，在菜单栏退出、强制退出和管理正在运行的 Mac 应用；[拾光 Shiguang](https://shiguang.lzhgus.com/zh/)，照片浏览与压缩工具，照片体积大幅变小，画质看不出差别；[Daydreamer](https://www.awesomemacapp.com/app/daydreamer)，开源的 macOS 护眼休息与专注工具，提醒移开视线并柔和屏幕。[MacWard](https://macward.lzhgus.com/zh/) 是一款开源应用，帮你了解 AI 编程工具能在你的 Mac 上做什么。全部应用见 [Awesome Mac App](https://www.awesomemacapp.com/)。

---

## 赞助商

<p align="center">
  <a href="https://www.infistar.cc/register?aff=XSJXPGN2&ref_source=link">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset=".github/assets/sponsors/infistar-dark.png" />
      <img src=".github/assets/sponsors/infistar-light.png" alt="Infistar.cc (赞助)" />
    </picture>
  </a>
  <br />
  <sub>赞助</sub>
</p>

---

## 为什么要做这个？

市面上好用的 macOS 截图工具都需要付费，CleanShot X 卖 $29，Cap (cap.so) 要 $58。它们确实做得很好，但我们觉得截图录屏这样的基础功能，不应该被付费墙挡住。

所以我们做了 Capso：一个功能完整的免费替代品，完全开源。底层的 CaptureKit、AnnotationKit、OCRKit 等模块都是独立的 SPM 包，你完全可以拿去用在自己的项目里。

Capso 是我们送给 macOS 社区的礼物。也希望它能成为一个现代 Swift 6 模块化应用的参考。

欢迎大家来试用、提 issue、贡献代码，一起把它做得更好！

---

## 功能特性

### All-in-One 全能截图
- **统一单面板截图 HUD**：屏幕宽度自适应悬浮工具栏（12 种工具 + 固定上下文属性行），一站式切换区域、全屏、窗口、滚动、计时器、OCR 或录屏
- **13×13 像素放大镜与实时取色**：选区过程中实时显示近邻放大网格与 sRGB HEX / RGB 色值（`Tab` 切换格式，`⌘C` 复制色值）
- **像素级微调选区**：拖拽或方向键微调选区（`1pt` / `⇧` `10pt`），快速切换比例与固定尺寸预设（自由、1:1、4:3、16:9、自定义），支持按次开关美化
- **原位标注**：在冻结选区上直接添加箭头（4 种样式）、形状、文字、荧光笔、局部放大镜和马赛克，完成后直接保存或复制

### 截图
- **区域截图**：拖拽选择，实时显示尺寸与像素放大镜；按 **R** 键循环切换比例与固定尺寸预设
- **全屏与窗口截图**：一键捕获全屏或智能吸附单个窗口
- **滚动截图**：将长网页、聊天记录、文档内容拼接成一张完整长图
- **快速操作**：浮动预览窗口，支持复制、保存、标注、OCR、翻译、云端分享、钉住与直接拖放

### 标注编辑器与一键脱敏
- **12 种专业标注工具**：选择、箭头（标准 / 实心 / 双向 / 渐细）、直线、矩形、椭圆、文字、荧光笔、隐私遮挡（马赛克 / 模糊 / 纯色）、计数器、自由画笔、聚光灯与**圆形局部放大镜（`M`，`1.5×–4×`，保证绝不泄露已遮挡内容）**
- **端侧一键隐私脱敏（Auto-Redact PII）**：本地 Apple Vision 自动识别邮箱、手机号、银行卡号、API Key / JWT 与 IP 地址，一键遮挡并支持单步撤销
- **精细控制**：选中标注后支持方向键像素级微调（`1pt` / `⇧` `10pt`）、样式预设、裁剪、撤销/重做与原位编辑
- **截图美化（Beautify）**：纯色、6 套精选渐变、Liquid Glass、多比例画布、自动边距平衡（Auto Balance）、内边距、圆角与柔和投影

### OCR 文字与二维码识别
- **即时 OCR**：框选区域后直接将识别文本复制到剪贴板
- **可视化 OCR**：高亮识别文本区域，点选复制单个文本块
- **原生二维码识别**：即时与可视化 OCR 均自动识别二维码，一键打开链接或复制内容

### 截图翻译
- **截图并翻译**：选择任意屏幕区域，先用 OCR 提取文字，再用系统翻译显示结果
- **灵活的语言控制**：在结果卡片中切换目标语言、将卡片钉在其他窗口上方，也可以从快速操作里直接翻译

### 截图历史
- **持久化记录**：在一个窗口中统一浏览截图、GIF 和录屏记录
- **内置快捷操作**：支持筛选、复制、保存、在 Finder 中显示、删除
- **保留策略控制**：可自动保存历史，并设置记录保留时长

### 钉到屏幕与更多
- **钉到屏幕**：将截图悬浮为置顶窗口，支持锁定和穿透点击模式
- **全局快捷键**：所有操作都可以自定义快捷键
- **偏好设置**：全面的设置面板，Apple Liquid Glass 风格
- **多语言支持**：英文、简体中文、繁体中文、日语、韩语、德语、法语、西班牙语、意大利语、巴西葡萄牙语、俄语、土耳其语

### 内置录屏与无损后期编辑器
- **视频（MP4 / HEVC）与 GIF 录制**：支持系统音频 + 麦克风同步录制、倒计时、暂停/重录以及可复用的 `.capso` 无损工程包
- **Metal GPU 运动模糊与矢量光标**：4 档 Metal 运动模糊（关闭 / 轻微 / 适中 / 强烈）、9 种高清矢量光标形态、光标大小缩放（`0.5×–2.5×`）与光标平滑
- **独立摄像头轨道**：录制为独立的 `camera.mov` 音视频流，后期随时调整形状（圆形 / 圆角矩形 / 方形）、位置、尺寸与 **缩放时自动缩小（Shrink on Zoom）**，并支持录制中点击全屏演示
- **四轨道无损时间线**：剪切（Cut）、智能缩放（Zoom）、隐私模糊（Blur，缩放期间严密跟随零外泄）以及**保音调变速段（`0.25×–8×`，支持局部静音）**
- **音频工作室**：时间轴居中音频波形、一键**自动剪静音（Cut Silences）**与**响度归一化（Normalize Audio，-18 dBFS + 防削波限幅器）**
- **无损按键轨与视频字幕**：后期自由开关按键显示（支持仅显示快捷键、位置/大小/外观）；支持 Apple 端侧语音识别自动生成字幕或导入/导出 SRT/VTT，提供 Pill / Outline / Light 烧录样式并自动避让按键胶囊
- **多画幅画布与背景**：支持 `Auto`、`16:9`、`4:3`、`1:1`、`4:5`、`9:16`，内置 6 套精选渐变、Liquid Glass、柔和投影与单遍快速导出

### 云端分享（可选）
- **自带存储** — 让 Capso 上传到你自己的 Cloudflare R2、AWS S3、腾讯云 COS 或阿里云 OSS 存储桶，我们从不运营托管服务
- **一键上传** — 截图后点击 Quick Access 中的云图标，在标注编辑器或 All-in-One 里按 **⌘U** 上传标注后的图片，或用 **⌥⇧0** 快捷键一步完成"截图并分享"
- **历史记录集成** — 在历史窗口中可以上传旧截图，或一键复制任意已分享过的链接
- **设置向导** —— 偏好设置 → 云端分享，约 5 分钟完成配置，自带"测试连接"和"重置配置"
- **零项目成本** — 文件归你，存储归你，账单归你（R2 提供 10 GB 免费额度 + 零出口流量费）

<p align="center">
  <img src=".github/assets/all-in-one.jpg" alt="All-in-One 全能截图 HUD" width="720"><br>
  <em>统一单面板 All-in-One 截图 HUD：框选、原位标注、放大镜与隐私遮挡一步到位</em>
</p>

<p align="center">
  <img src=".github/assets/magnifier.jpg" alt="13×13 像素放大镜与取色" width="720"><br>
  <em>选区 13×13 像素放大镜与实时 sRGB HEX / RGB 取色器</em>
</p>

<p align="center">
  <img src=".github/assets/annotation.jpeg" alt="标注编辑器" width="720"><br>
  <em>原位与完整标注编辑器：渐细箭头、2× 圆形局部放大镜、形状与编号计数器</em>
</p>

<p align="center">
  <img src=".github/assets/auto-redact.jpg" alt="端侧一键隐私脱敏 Auto-Redact" width="720"><br>
  <em>端侧一键隐私脱敏（Auto-Redact）：本地 Apple Vision 自动识别并遮盖邮箱与敏感信息</em>
</p>

<p align="center">
  <img src=".github/assets/beautify.jpeg" alt="截图美化" width="720"><br>
  <em>截图美化：精选渐变、Liquid Glass、圆角与柔和投影，即截即发</em>
</p>

<p align="center">
  <img src=".github/assets/ocr.jpg" alt="OCR 文字识别" width="720"><br>
  <em>本地 OCR 与二维码识别：框选任意屏幕区域即可直接复制文字</em>
</p>

<p align="center">
  <img src=".github/assets/quick-access.jpg" alt="Quick Access 快速操作浮窗" width="720"><br>
  <em>Quick Access 悬浮预览：一键复制、保存、标注、OCR、钉屏或直接拖入任意应用</em>
</p>

<p align="center">
  <img src=".github/assets/pin.jpg" alt="钉到屏幕" width="720"><br>
  <em>钉到屏幕（Pin to Screen）：置顶参考浮窗，支持穿透点击锁定模式</em>
</p>

<p align="center">
  <img src=".github/assets/recording-editor.jpg" alt="内置无损录屏后期编辑器" width="720"><br>
  <em>加分项：内置录屏与无损四轨道视频编辑器（剪切 / 缩放 / 模糊 / 变速 / 音频 / 字幕）</em>
</p>

## 功能对比

| | CleanShot X | Shottr | Cap (cap.so) | **Capso** |
|---|---|---|---|---|
| 截图与滚动长图 | 完整 | 完整 | 基础 | **完整** |
| All-in-One HUD 与 13×13 放大镜 | 有 | 仅放大镜 | 无 | **完整** |
| 标注与 2× 局部放大镜 | 高级 | 高级 | 基础 | **高级（12 工具 + 放大镜）** |
| 端侧隐私自动脱敏 & 二维码 OCR | 手动 | OCR + 二维码 | 无 | **有（端侧 Apple Vision）** |
| 钉到屏幕 & 截图美化 | 有 | 仅钉屏 | 仅美化 | **完整** |
| 内置录屏 | 视频 + GIF | 无 | 视频 + GIF | **视频 + GIF** |
| 无损录屏后期编辑器 | 基础裁剪 | 无 | 有 | **完整（运动模糊 / 缩放 / 变速 / 字幕）** |
| 独立摄像头轨 | 仅叠加层 | 无 | 有 | **有（缩放自动缩小）** |
| 原生 Swift | 是 | 是 | 否（Tauri） | **是（Swift 6 + Metal）** |
| 开源 | 否 | 否 | 部分 | **是（MIT）** |
| 价格 | $29 | $8 | $58 | **免费** |

---

## 从源码构建

**环境要求：** Xcode 16+、macOS 15.0+、[XcodeGen](https://github.com/yonaskolb/XcodeGen)

```bash
# 安装 XcodeGen
brew install xcodegen

# 克隆并构建
git clone https://github.com/lzhgus/Capso.git
cd Capso
xcodegen generate
open Capso.xcodeproj
# 在 Xcode 中运行 Cmd+R
```

也可以通过命令行构建：

```bash
xcodegen generate
xcodebuild -project Capso.xcodeproj -scheme Capso -configuration Release build
```

---

## 架构

Capso 采用模块化的 SPM 架构。App 本身是一个很薄的 SwiftUI + AppKit 壳层，核心能力分布在 12 个独立的包中。

```
Capso/
├── App/                     # 主 App（薄壳层）
│   ├── CapsoApp.swift       # @main 入口
│   ├── MenuBar/             # 菜单栏
│   ├── Capture/             # 截图、All-in-One HUD、钉到屏幕
│   ├── Recording/           # 录屏
│   ├── Editor/              # 录屏编辑器、时间线、预览、导出 UI
│   ├── Camera/              # 摄像头画中画
│   ├── AnnotationEditor/    # 标注编辑器、原位标注 + 美化
│   ├── OCR/                 # 文字识别
│   ├── Translation/         # 截图翻译流程与结果卡片
│   ├── History/             # 截图历史窗口
│   ├── QuickAccess/         # 快速操作浮窗
│   └── Preferences/         # 设置
├── Packages/
│   ├── SharedKit/           # 设置、权限、工具类
│   ├── CaptureKit/          # ScreenCaptureKit 封装
│   ├── RecordingKit/        # 录屏引擎
│   ├── CameraKit/           # AVFoundation 摄像头
│   ├── AnnotationKit/       # 绘制/标注系统
│   ├── OCRKit/              # Vision 框架 OCR
│   ├── ExportKit/           # 视频/GIF 导出 + 录屏编辑器合成导出
│   ├── EffectsKit/          # 光标遥测、点击高亮、特效
│   ├── EditorKit/           # 录屏编辑器模型、合成器、缩放/光标逻辑
│   ├── HistoryKit/          # 持久化截图/录屏历史
│   ├── ShareKit/            # 云端分享目标与上传
│   └── TranslationKit/      # 基于 OCR 的翻译服务模型
└── project.yml              # XcodeGen 项目定义
```

每个包可以独立测试：

```bash
swift test --package-path Packages/SharedKit
swift test --package-path Packages/AnnotationKit
# ...
```

这种模块化设计意味着你可以把 `CaptureKit` 或 `AnnotationKit` 单独嵌入自己的 App 里，不需要依赖整个 Capso。这是 Electron 和 Tauri 方案做不到的。

---

## 路线图

- 标尺、图片叠加等更多标注工具
- 文字标注支持 Emoji 和自定义字体
- Raycast / Apple 快捷指令集成
- 更多 S3 兼容云存储支持（如 Backblaze B2）

查看 [Issues](https://github.com/lzhgus/Capso/issues) 了解当前进展，查看 [GitHub Releases](https://github.com/lzhgus/Capso/releases) 了解版本历史。非常欢迎 PR 和建议！

---

## 参与贡献

详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

无论是修个 typo 还是贡献一个新功能，我们都非常欢迎。如果你有任何想法，开个 issue 聊一聊就好。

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

## 许可证

Capso 采用 [MIT 许可证](LICENSE)。

---

## 支持我们

- [报告 Bug](https://github.com/lzhgus/Capso/issues/new?template=bug_report.yml)
- [功能建议](https://github.com/lzhgus/Capso/issues/new?template=feature_request.yml)
- [在 X 上关注 @lzhgus](https://x.com/lzhgus)，获取版本更新、开发幕后和更多 macOS 工具

如果 Capso 为你节省了时间，一点小小的支持就能让它持续打磨 — 更多细节，更多功能，更少 Bug。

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
  由 Capso 项目开放构建。
</p>

<p align="center">
  <sub>作者的其他 Mac 应用： <a href="https://www.awesomemacapp.com/app/macquit">MacQuit</a> · <a href="https://shiguang.lzhgus.com/zh/">拾光 Shiguang</a> · <a href="https://www.awesomemacapp.com/app/daydreamer">Daydreamer</a> · <a href="https://macward.lzhgus.com/zh/">MacWard</a> · <a href="https://www.awesomemacapp.com/">Awesome Mac App</a></sub>
</p>
