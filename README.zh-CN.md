<p align="right">
  <a href="README.md">English</a> | <strong>简体中文</strong> | <a href="README.ja.md">日本語</a> | <a href="README.ko.md">한국어</a>
</p>

# Capso

**开源的 macOS 截图与录屏工具**

一个免费、原生的 CleanShot X 替代品，使用 Swift 6.0 和 SwiftUI 构建，支持 macOS 15.0+。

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

> **作者的另一款应用：**[拾光 Shiguang](https://shiguang.lzhgus.com/zh/)，Mac 照片浏览与压缩工具，照片体积大幅变小，画质看不出差别。可免费试用。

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

市面上好用的 macOS 截图工具都需要付费，CleanShot X 卖 $29，Cap 要 $58。它们确实做得很好，但我们觉得截图录屏这样的基础功能，不应该被付费墙挡住。

所以我们做了 Capso：一个功能完整的免费替代品，完全开源。底层的 CaptureKit、AnnotationKit、OCRKit 等模块都是独立的 SPM 包，你完全可以拿去用在自己的项目里。

Capso 是我们送给 macOS 社区的礼物。也希望它能成为一个现代 Swift 6 模块化应用的参考。

欢迎大家来试用、提 issue、贡献代码，一起把它做得更好！

---

## 功能特性

### 智能截图与录屏

新安装默认只启用两个全局快捷键。**⌥⇧1** 打开智能截图，**⌥⇧2** 打开智能录屏。两者都可以单击选择窗口、拖动框选区域，或按 **F** 选择鼠标所在的整块屏幕。

升级会保留原来的快捷键，包括自行修改和已停用的键。要采用新布局，请在 **设置 → 快捷键 → 切换为双快捷键…** 确认替换。此操作会清除其他全局绑定，保留手动追加字幕的快捷键。单项功能可在「高级快捷键」中重新绑定。

- **选区工具栏** — 按回车复制，按 **⌘S** 保存，按 **Esc** 取消。选「长截图」可直接用当前选区开始滚动截图或字幕长截图。「更多」里还有翻译、定时截图和录制选区等操作。
- **快速截图** — 在「设置 → 截图」中开启后，选区确定即复制。松开鼠标时按住 **⌘** 可临时显示工具栏。
- **可调整选区**：截图前可以拖拽移动、放大或缩小选区，周围变暗、选中区域保持明亮
- **比例与固定尺寸预设**　快速切换自由比例、1:1、4:3、16:9 和自定义尺寸。固定尺寸以屏幕点（pt）为单位。
- **原位标注**：直接在截取区域上添加箭头、形状、文字、荧光笔和马赛克，最后再保存或复制

### 截图
- **区域截图**　拖动时实时显示选区尺寸。按 **R** 可在 1:1、16:9、1920 × 1080 pt 和自定义预设之间切换。
- **全屏截图**：一键捕获整个屏幕
- **窗口截图**：点击任意窗口即可捕获
- **滚动截图** — 框选后选择 **长截图 → 滚动截图**，点「开始截图」并缓慢向下滚动。点「完成」生成长图，按 Esc 取消。浮条上的预览按钮可以随时打开或收起侧边预览。
- **快速操作**：浮动预览窗口，支持复制、保存、标注、OCR、钉住、拖放

### 字幕长截图

第一帧保留整幅画面，之后只向下拼接字幕区域的原图。

<p align="center">
  <img src=".github/assets/smart-capture/subtitle-region.png" alt="直接在播放器画面上框选字幕区域，左侧显示首帧，下方浮条提供开始截图按钮" width="600">
</p>

- **屏幕播放** — 在智能截图中框住播放器画面，选择 **长截图 → 字幕长截图**。在原画面上拖出字幕区域，拖动上下边缘调整高度。在与滚动截图相同的浮条上选「手动」或「自动」，点「开始截图」后就能继续操作播放器。
- **手动追加** — 下一句出现时点「追加字幕」，也可以在播放器中按 **⌥⇧↩**。要调整字幕区域，点裁剪图标，调整后点「应用」。
- **自动识别** — 本机 OCR 随播放持续取帧，跳过空白和连续重复的字幕。可暂停、继续、切回手动补截，或直接点「完成」。
- **整理和保存** — 点浮条上的预览按钮展开长图。手动模式或暂停时，可选中字幕条上下移动或删除。点「…」可复制、保存 PNG，或在追加第一条字幕前重截首帧。点「完成」按常规截图设置处理。

**本地视频** 从菜单栏的 **更多截图与录屏工具 → 字幕长截图 → 打开视频…** 进入独立编辑窗口。按空格播放或暂停，左右方向键逐帧定位，按回车手动追加。自动模式下点「开始识别」，从当前位置每秒取约 3 帧。

自动模式只识别画面中可见的文字。外接字幕请先在播放器中打开，再截取屏幕。短暂闪过、模糊或花体字幕可能漏识别。长图最多 30,000 像素高，总像素上限为 6,400 万，达到上限可分段保存。

### 录屏

<p align="center">
  <img src=".github/assets/smart-capture/recording.png" alt="智能录屏面板，已选择 MP4、原始尺寸、30 fps 和直接保存" width="468">
</p>

选区后可以切换格式、分辨率和帧率，左上角显示预计输出尺寸。选区会等比缩小，不会放大。按回车以当前设置录制，按 **⌥↩** 直接录制 GIF。两种格式分别记住上次使用的尺寸和帧率。

- **MP4** — 原始尺寸、4K、1080p 或 720p，可选 15、24、30、60 fps。静止画面的实际帧率可能更低。
- **GIF** — 长边上限为 1920、1080 或 720 像素，可选 10、15、20、25 fps，不采集音频。长片段会降低采样帧率以限制在 600 帧以内。
- **录制结束后** — 可选显示预览、直接保存到导出目录或打开编辑器。直接保存失败时，预览会保留，方便重试。
- **摄像头画中画**：4 种形状（圆形、方形、竖屏、横屏），可拖动调整大小，自动吸附角落
- **摄像头演示模式**：点击画中画全屏展示，再点击恢复
- **系统音频 + 麦克风**同时录制
- **录制控制**：暂停、停止、重新开始、删除、计时器
- **自动复制到剪贴板**：可选将完成的录屏导出为 MP4 或 GIF 文件，随时粘贴
- **倒计时提示**：录制前 3-2-1 倒计时
- **导出质量预设**：最高画质、社交媒体、网页三挡可选
- **录屏编辑器**：在一个流程里完成裁剪、缩放建议、光标平滑、背景样式和 MP4/GIF 导出
- **实时合成预览**：导出前即可预览缩放、光标和背景效果

### 标注编辑器
- 箭头、矩形、椭圆、文字、自由绘制、马赛克/模糊、裁剪
- 荧光笔和计数器（编号标记）工具
- 颜色选择器、描边控制、撤销/重做
- **原位编辑模式**：区域截图后可以直接在原位置标注，不需要先保存原始截图
- **截图美化**：背景色、内边距、圆角、阴影，一键出图

### OCR 文字识别
- **即时 OCR**：选择区域后文字自动复制到剪贴板
- **可视化 OCR**：高亮显示识别区域，点击选择单个文本块

### 截图翻译
- **截图并翻译**：选择任意屏幕区域，先用 OCR 提取文字，再用系统翻译显示结果
- **灵活的语言控制**：在结果卡片中切换目标语言、将卡片钉在其他窗口上方，也可以从快速操作里直接翻译

### 更多
- **钉到屏幕**：将截图悬浮为置顶窗口，支持锁定和穿透点击模式
- **全局快捷键**：所有操作都可以自定义快捷键
- **偏好设置**：全面的设置面板，Apple Liquid Glass 风格
- **多语言支持**：英文、简体中文、繁体中文、日语、韩语、德语、法语、西班牙语、意大利语、巴西葡萄牙语、俄语、土耳其语

### 云端分享（可选）
- **自带存储** — 让 Capso 上传到你自己的 Cloudflare R2 桶，我们从不运营托管服务
- **一键上传** — 配置云端分享后，在智能截图中选择 **更多 → 上传到云端**，或点击 Quick Access 中的云图标。
- **设置向导** —— 偏好设置 → 云端分享，约 5 分钟完成 R2 配置，自带"测试连接"和"重置配置"
- **零项目成本** — 文件归你，存储归你，账单归你（R2 提供 10 GB 免费额度 + 零出口流量费）
- 即将支持：Backblaze B2、AWS S3、通用 S3 兼容存储

<p align="center">
  <img src=".github/assets/annotation.jpeg" alt="标注编辑器" width="600"><br>
  <em>标注编辑器：绘图工具、计数器和标记</em>
</p>

<p align="center">
  <img src=".github/assets/beautify.jpeg" alt="截图美化" width="600"><br>
  <em>截图美化：背景、内边距、圆角、阴影</em>
</p>

<p align="center">
  <img src=".github/assets/recording-pip.jpeg" alt="摄像头画中画录屏" width="600"><br>
  <em>录屏 + 摄像头画中画 + GIF/视频选项</em>
</p>

<p align="center">
  <img src=".github/assets/smart-capture/subtitle-preview.png" alt="屏幕字幕长截图，播放器左侧预览首帧和两条追加的字幕" width="600"><br>
  <em>截取屏幕字幕时，可直接操作播放器，在侧边预览中整理字幕</em>
</p>

<p align="center">
  <img src=".github/assets/subtitle-capture.png" alt="左侧框选视频字幕，右侧预览完整首帧和两条追加的字幕" width="600"><br>
  <em>本地视频的字幕长截图编辑窗口，右侧预览完整首帧和追加的字幕</em>
</p>

## 功能对比

| | CleanShot X | Shottr | Cap | **Capso** |
|---|---|---|---|---|
| 截图 | 完整 | 完整 | 基础 | **完整** |
| All-in-One HUD | 有 | 无 | 无 | **有** |
| 录屏 | 视频 + GIF | 无 | 视频 + GIF | **视频 + GIF** |
| 摄像头画中画 | 有 | 无 | 有 | **有（4 种形状）** |
| OCR | 有 | 有 | 无 | **有** |
| 标注 | 高级 | 高级 | 基础 | **高级** |
| 钉到屏幕 | 有 | 有 | 无 | **有** |
| 截图美化 | 有 | 无 | 有 | **有** |
| 原生 Swift | 是 | 是 | 否（Tauri） | **是（Swift 6）** |
| 开源 | 否 | 否 | 部分 | **是** |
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

Capso 采用模块化的 SPM 架构。App 本身是一个很薄的 SwiftUI + AppKit 壳层，核心能力分布在 11 个独立的包中。

```
Capso/
├── App/                     # 主 App（薄壳层）
│   ├── CapsoApp.swift       # @main 入口
│   ├── MenuBar/             # 菜单栏
│   ├── Capture/             # 截图、All-in-One HUD、钉到屏幕
│   ├── SubtitleCapture/     # 手动与自动字幕长截图窗口及视图
│   ├── Recording/           # 录屏
│   ├── Editor/              # 录屏编辑器、时间线、预览、导出 UI
│   ├── Camera/              # 摄像头画中画
│   ├── AnnotationEditor/    # 标注编辑器、原位标注 + 美化
│   ├── OCR/                 # 文字识别
│   ├── Translation/         # 截图翻译流程与结果卡片
│   ├── QuickAccess/         # 快速操作浮窗
│   ├── Preferences/         # 设置
│   └── Support/             # App 层通用辅助工具（快捷键、窗口拖拽、本地化错误）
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

- 聚光灯、放大镜、标尺、图片叠加等标注工具
- 文字标注支持 Emoji 和自定义字体
- URL Scheme API
- Raycast / 快捷指令集成

查看 [Issues](https://github.com/lzhgus/Capso/issues) 了解当前进展，查看 [GitHub Releases](https://github.com/lzhgus/Capso/releases) 了解版本历史。非常欢迎 PR 和建议！

---

## 参与贡献

详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

无论是修个 typo 还是贡献一个新功能，我们都非常欢迎。如果你有任何想法，开个 issue 聊一聊就好。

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
  <sub>作者的其他 Mac 应用： <a href="https://shiguang.lzhgus.com/zh/">拾光</a> · <a href="https://github.com/lzhgus/menubloom">Menubloom</a> · <a href="https://github.com/lzhgus/agent-kanban">Agent Kanban</a></sub>
</p>
