<p align="right">
  <strong>English</strong> | <a href="README.zh-CN.md">简体中文</a> | <a href="README.zh-TW.md">繁體中文</a> | <a href="README.ja.md">日本語</a> | <a href="README.ko.md">한국어</a>
</p>

# Capso

**A free, open-source screenshot tool for macOS — with built-in annotation, OCR, and screen recording.**

A native, feature-rich alternative to CleanShot X. Built with Swift 6.0, SwiftUI, and Metal for macOS 15.0+.

[![macOS 15+](https://img.shields.io/badge/macOS-15.0%2B-blue)](https://www.apple.com/macos/)
[![Swift 6.0](https://img.shields.io/badge/Swift-6.0-orange)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/lzhgus/Capso?style=social)](https://github.com/lzhgus/Capso/stargazers)

<p align="center">
  <a href="https://www.producthunt.com/products/capso?embed=true&utm_source=badge-top-post-badge&utm_medium=badge&utm_campaign=badge-capso" target="_blank" rel="noopener noreferrer"><img alt="Capso - Free open-source screenshot &amp; screen recorder for Mac | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/top-post-badge.svg?post_id=1120330&theme=light&period=daily&t=1776201173308"></a>
</p>

<p align="center">
  <img src=".github/assets/hero.gif" alt="Capso Demo" width="720">
</p>

<p align="center">
  <a href="https://dl.lzhgus.com/capso/latest?src=readme"><strong>Download &rarr;</strong></a> &nbsp;&bull;&nbsp;
  <a href="https://x.com/lzhgus">Follow @lzhgus</a> &nbsp;&bull;&nbsp;
  <a href="https://www.awesomemacapp.com/app/capso">Website</a> &nbsp;&bull;&nbsp;
  <a href="#features">Features</a> &nbsp;&bull;&nbsp;
  <a href="#build-from-source">Build from Source</a>
</p>

---

## Download

Grab the latest signed, notarized DMG from [**GitHub Releases →**](https://dl.lzhgus.com/capso/latest?src=readme)

Or install via Homebrew:

```bash
brew install --cask capso
```

Or [build from source](#build-from-source).

> Screen recording, camera, and microphone permissions are required. The app will prompt on first use.

> **Also from the author:** [MacQuit](https://www.awesomemacapp.com/app/macquit) quits, force quits, and manages running Mac apps from the menu bar. [Shiguang 拾光](https://shiguang.lzhgus.com/) is a photo viewer that shrinks photos with no visible difference. [Daydreamer](https://www.awesomemacapp.com/app/daydreamer) is an open-source eye-care break reminder and screen softener. [MacWard](https://macward.lzhgus.com/) is an open-source app that shows what AI coding tools can do on your Mac. See all apps at [Awesome Mac App](https://www.awesomemacapp.com/).

---

## Why Open Source?

Every macOS screenshot tool worth using costs money — CleanShot X is $29, Cap (cap.so) is $58. They're excellent apps, but a core productivity feature shouldn't be locked behind a paywall.

Capso is our answer: a **fully native, feature-complete alternative** that's free forever, built in the open, and architected so the underlying pieces (CaptureKit, AnnotationKit, OCRKit…) are reusable SPM packages you can drop into your own app.

Capso exists to give back to the macOS community and to show what a modern, modular Swift 6 app can look like.

---

## Features

### All-in-One Capture
- **Unified single-panel capture HUD** — choose Area, Fullscreen, Window, Scrolling, Timer, OCR, or Recording from one screen-width-anchored floating toolbar (12 tools + contextual options row)
- **13×13 Pixel Magnifier & live color picker** — nearest-neighbor zoom loupe during selection with real-time sRGB HEX / RGB readout (`Tab` to toggle format, `⌘C` to copy)
- **Pixel-precise selection** — drag to resize or nudge with arrow keys (`1pt` / `⇧` `10pt`), cycle aspect-ratio & fixed-size presets (`Freeform`, `1:1`, `4:3`, `16:9`, custom), and toggle per-session Beautify
- **Inline annotation** — draw arrows (4 styles), shapes, text, highlights, Loupe magnifiers, and pixelation directly on the frozen selection before saving or copying

### Screenshots
- **Area capture** — drag to select with live dimensions, pixel magnifier, and aspect-ratio / fixed-size presets (`R` to cycle)
- **Fullscreen & window capture** — one-click full screen or window capture with smart snapping
- **Scrolling capture** — stitch long webpages, chat threads, and documents into one seamless image
- **Quick Access** — floating preview with copy, save, annotate, OCR, translate, cloud share, pin, and a drag handle for dropping directly into other apps

### Annotation Editor & Auto-Redact
- **12 built-in tools** — Select, Arrow (Standard, Filled, Double, Tapered), Line, Rectangle, Ellipse, Text, Highlighter, Redact (Pixelate / Blur / Solid), Counter, Freehand, Spotlight, and **Circular Loupe Magnifier (`M`, `1.5×–4×`)** guaranteed never to leak redacted content
- **On-device PII Auto-Redact** — Apple Vision scans for emails, phone numbers, card numbers, API keys/JWTs, and IP addresses and redacts them in one click with single-step undo
- **Precision editing** — nudge selected annotations with arrow keys (`1pt` / `⇧` `10pt`), save style presets, crop, undo/redo, and annotate in place
- **Screenshot Beautification** — Solid, 6 curated Gradients, Liquid Glass, multi-aspect ratios (`1:1`, `4:3`, `16:9`, `4:5`, `9:16`), Auto Balance, padding, rounded corners, and soft shadows

### OCR & QR Code Recognition
- **Instant OCR** — select an area and copy recognized text straight to the clipboard
- **Visual OCR** — highlight detected text blocks and click individual blocks to copy
- **QR Code Recognition** — natively detects QR codes in Instant & Visual OCR so you can open links or copy payloads in one click

### Translation
- **Capture & Translate** — select any screen area, extract text with OCR, and show translated text in a floating card
- **Flexible language controls** — change the target language from the result card, pin it above other windows, or launch translation from Quick Access

### Screenshot History
- **Persistent library** — browse screenshots, GIFs, and recordings in one place
- **Built-in actions** — filter captures, copy, save, show in Finder, and delete without leaving Capso
- **Retention controls** — keep history automatically and choose how long entries stay around

### Pin to Screen & More
- **Pin to Screen** — float screenshots as always-on-top windows with lock/click-through mode
- **Global keyboard shortcuts** — fully configurable
- **Preferences** — comprehensive settings with Apple Liquid Glass design
- **Localization** — English, Simplified Chinese, Traditional Chinese, Japanese, Korean, German, French, Spanish, Italian, Brazilian Portuguese, Russian, Turkish

### Built-In Screen Recording & Non-Destructive Video Editor
- **Video (MP4 / HEVC)** and **GIF** recording with system audio + microphone capture, countdown overlay, pause/restart controls, and reusable `.capso` project bundles
- **Metal GPU Motion Blur & Vector Cursors** — 4-level Metal motion blur (Off / Subtle / Medium / Strong), 9 crisp resolution-independent vector cursors, scalable cursor size (`0.5×–2.5×`), and cursor smoothing
- **Independent Webcam Track** — recorded to its own `camera.mov` stream so you can change shape (circle, rounded rect, square), corner, size, and **Shrink on Zoom** *after* recording — plus live fullscreen presentation mode
- **Edit by Transcript** — select words and press Delete to cut picture, sound, and captions together; speech recognition runs on your Mac (macOS 26 or later)
- **Highlight Boxes & Arrows** — point viewers to the right place, with marks that follow your zooms; show shortcuts as keycaps and fast parts with a speed label
- **Blur That Follows Scrolling** — turn on Follow Content and the blur moves with the content on your Mac; following is approximate, so check the video before you share it
- **5-Lane Non-Destructive Timeline** — Mark, Cut, Zoom (with smart suggestions), Privacy Blur (locked accurately through zoom), and pitch-preserved **Speed Segments (`0.25×–8×`)** with optional audio mute
- **Audio Studio** — centered audio waveform, one-click **Cut Silences**, and **Normalize Audio** (`-18 dBFS` with soft anti-clipping limiter)
- **Lossless Keystrokes & Video Captions** — toggle recorded keystrokes (`Shortcuts Only`, position, size, style) post-recording; auto-generate captions on-device with Apple Speech or import SRT & VTT and export SRT with burned-in styles (`Pill`, `Outline`, `Light`) that automatically dodge keystroke badges
- **Multi-Aspect Canvas & Backgrounds** — `Auto`, `16:9`, `4:3`, `1:1`, `4:5`, `9:16` with 6 curated gradients, Liquid Glass, soft shadows, and single-pass export

### Cloud Sharing (Optional)
- **Bring-your-own storage** — point Capso at your own Cloudflare R2, AWS S3, Tencent Cloud COS, or Alibaba Cloud OSS bucket
- **[Capso Cloud](https://capso.app)** — sign in to this optional paid service to share screenshots and recordings by link
- **One-click upload** — click the cloud icon in Quick Access, press **⌘U** in the annotation editor or All-in-One to share the marked-up image, or use the **⌥⇧0** shortcut to capture-and-share in one step
- **History integration** — upload past captures from the History window, or copy any previously-shared link with one click
- **Setup wizard** in Preferences → Cloud Share — 5-minute guided configuration, with Test Connection and Reset
- **Zero project cost** — your captures, your storage, your bill (R2 has 10 GB free + zero egress fees)

<p align="center">
  <img src=".github/assets/all-in-one.jpg" alt="All-in-One Capture HUD" width="720"><br>
  <em>Unified All-in-One capture HUD — select, annotate, magnify, or redact before saving</em>
</p>

<p align="center">
  <img src=".github/assets/magnifier.jpg" alt="13×13 Pixel Magnifier and Color Picker" width="720"><br>
  <em>13×13 pixel magnifier with live sRGB HEX / RGB color picker during selection</em>
</p>

<p align="center">
  <img src=".github/assets/annotation.jpeg" alt="Annotation Editor" width="720"><br>
  <em>In-place & full annotation editor — tapered arrows, 2× circular Loupe magnifier, shapes, and counters</em>
</p>

<p align="center">
  <img src=".github/assets/auto-redact.jpg" alt="One-Click On-Device PII Auto-Redact" width="720"><br>
  <em>One-click on-device PII Auto-Redact — Apple Vision detects and hides emails and secrets locally</em>
</p>

<p align="center">
  <img src=".github/assets/beautify.jpeg" alt="Screenshot Beautification" width="720"><br>
  <em>Screenshot beautification — curated gradients, Liquid Glass, rounded corners, and soft shadows</em>
</p>

<p align="center">
  <img src=".github/assets/ocr.jpg" alt="Instant and Visual OCR" width="720"><br>
  <em>On-device OCR & QR recognition — extract and copy text straight from any screen region</em>
</p>

<p align="center">
  <img src=".github/assets/quick-access.jpg" alt="Quick Access Floating Preview" width="720"><br>
  <em>Quick Access floating preview — copy, save, annotate, OCR, pin, or drag directly into any app</em>
</p>

<p align="center">
  <img src=".github/assets/pin.jpg" alt="Pin to Screen" width="720"><br>
  <em>Pin to Screen — keep reference captures floating always-on-top with click-through lock mode</em>
</p>

<p align="center">
  <img src=".github/assets/recording-editor.jpg" alt="Built-In Non-Destructive Recording Editor" width="720"><br>
  <em>Bonus: built-in screen recording & non-destructive 5-lane video editor (Transcript, Marks, Cut, Zoom, Blur, Speed, Audio, Captions)</em>
</p>

## Comparison

| | CleanShot X | Shottr | Cap (cap.so) | **Capso** |
|---|---|---|---|---|
| Screenshots & Scrolling | Full | Full | Basic | **Full** |
| All-in-One HUD & 13×13 Magnifier | Yes | Magnifier only | No | **Yes** |
| Annotation & 2× Loupe | Advanced | Advanced | Basic | **Advanced (12 tools + Loupe)** |
| On-Device PII Auto-Redact & QR OCR | Manual | OCR + QR | No | **Yes (On-device Vision)** |
| Pin to Screen & Beautify | Yes | Pin only | Beautify only | **Yes** |
| Built-in Screen Recording | Video + GIF | No | Video + GIF | **Video + GIF** |
| Non-Destructive Video Editor | Basic trim | No | Yes | **Full (Transcript, Marks, Motion Blur, Zoom, Speed, Captions)** |
| Independent Webcam Track | Overlay only | No | Yes | **Yes (Shrink on Zoom)** |
| Native Swift | Yes | Yes | No (Tauri) | **Yes (Swift 6 + Metal)** |
| Open Source | No | No | Partial | **Yes (MIT)** |
| Price | $29 | $8 | $58 | **Free** |

---

## Build from Source

**Requirements:** Xcode 16+, macOS 15.0+, [XcodeGen](https://github.com/yonaskolb/XcodeGen)

```bash
# Install XcodeGen if you don't have it
brew install xcodegen

# Clone and build
git clone https://github.com/lzhgus/Capso.git
cd Capso
xcodegen generate
open Capso.xcodeproj
# Build and run in Xcode (Cmd+R)
```

Or build from the command line:

```bash
xcodegen generate
xcodebuild -project Capso.xcodeproj -scheme Capso -configuration Release build
```

---

## Architecture

Capso uses a modular SPM (Swift Package Manager) architecture. The app is a thin SwiftUI + AppKit shell; all core capabilities live in 12 independent packages.

```
Capso/
├── App/                     # Main app target (thin shell)
│   ├── CapsoApp.swift       # @main entry point
│   ├── MenuBar/             # Menu bar controller
│   ├── Capture/             # Capture overlay, All-in-One HUD, pinned screenshots
│   ├── Recording/           # Recording coordinator, controls, toolbar
│   ├── Editor/              # Recording editor, timeline, preview, export UI
│   ├── Camera/              # Webcam PiP window
│   ├── AnnotationEditor/    # Annotation editor, inline annotation + beautify
│   ├── OCR/                 # OCR coordinator, overlay, toast
│   ├── Translation/         # Capture translation flow and result card
│   ├── History/             # Screenshot history window
│   ├── QuickAccess/         # Floating preview window
│   └── Preferences/         # Settings window
├── Packages/
│   ├── SharedKit/           # Settings, permissions, utilities
│   ├── CaptureKit/          # ScreenCaptureKit wrapper
│   ├── RecordingKit/        # Screen recording engine
│   ├── CameraKit/           # AVFoundation webcam capture
│   ├── AnnotationKit/       # Drawing/annotation system
│   ├── OCRKit/              # Vision framework OCR
│   ├── ExportKit/           # Video/GIF export + composited editor export
│   ├── EffectsKit/          # Cursor telemetry, click highlights, effects
│   ├── EditorKit/           # Recording editor models, compositor, zoom/cursor logic
│   ├── HistoryKit/          # Persistent screenshot/recording history
│   ├── ShareKit/            # Cloud sharing destinations and uploads
│   └── TranslationKit/      # OCR-backed translation service models
└── project.yml              # XcodeGen project definition
```

Each package can be tested independently:

```bash
swift test --package-path Packages/SharedKit
swift test --package-path Packages/AnnotationKit
# etc.
```

The package split means you can embed, for example, `CaptureKit` or `AnnotationKit` in your own app without pulling in the entire Capso shell — something no Electron- or Tauri-based alternative can offer.

---

## Roadmap

- Ruler and image overlay annotation tools
- Emoji support and custom fonts in text annotations
- Raycast / Apple Shortcuts integration
- Additional S3-compatible cloud share providers (e.g. Backblaze B2)

See [open issues](https://github.com/lzhgus/Capso/issues) for current priorities and [GitHub Releases](https://github.com/lzhgus/Capso/releases) for version history. Contributions welcome!

---

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup and guidelines.

---

## Contributors

Thanks to everyone who has contributed to Capso.

<p align="center">
  <a href="https://github.com/lzhgus/Capso/graphs/contributors">
    <img src="https://contrib.rocks/image?repo=lzhgus/Capso" alt="Capso contributors">
  </a>
</p>

<p align="center">
  <sub><a href="./CONTRIBUTING.md">Join them</a> and help make Capso better.</sub>
</p>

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

## License

Capso is licensed under the [MIT License](LICENSE).

---

## Support

- [Report a bug](https://github.com/lzhgus/Capso/issues/new?template=bug_report.yml)
- [Request a feature](https://github.com/lzhgus/Capso/issues/new?template=feature_request.yml)
- [Follow @lzhgus on X](https://x.com/lzhgus) for release notes and behind-the-scenes updates

If Capso saves you time, a small tip keeps it growing — every bit funds more polish, more features, fewer bugs.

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
  Built in the open by the Capso project.
</p>

<p align="center">
  <sub>More Mac apps by the author: <a href="https://www.awesomemacapp.com/app/macquit">MacQuit</a> · <a href="https://shiguang.lzhgus.com/">Shiguang 拾光</a> · <a href="https://www.awesomemacapp.com/app/daydreamer">Daydreamer</a> · <a href="https://macward.lzhgus.com/">MacWard</a> · <a href="https://www.awesomemacapp.com/">Awesome Mac App</a></sub>
</p>
