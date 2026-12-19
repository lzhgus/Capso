<p align="right">
  <strong>English</strong> | <a href="README.zh-CN.md">简体中文</a> | <a href="README.ja.md">日本語</a> | <a href="README.ko.md">한국어</a>
</p>

# Capso

**Open-source screenshot and screen recording for macOS.**

A native, feature-rich alternative to CleanShot X. Built with Swift 6.0 and SwiftUI, targeting macOS 15.0+.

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
  <a href="https://github.com/lzhgus/Capso/releases/latest"><strong>Download &rarr;</strong></a> &nbsp;&bull;&nbsp;
  <a href="https://x.com/lzhgus">Follow @lzhgus</a> &nbsp;&bull;&nbsp;
  <a href="#features">Features</a> &nbsp;&bull;&nbsp;
  <a href="#build-from-source">Build from Source</a>
</p>

---

## Download

Grab the latest signed, notarized DMG from [**GitHub Releases →**](https://github.com/lzhgus/Capso/releases/latest)

Or install via Homebrew:

```bash
brew install --cask capso
```

Or [build from source](#build-from-source).

> Screen recording, camera, and microphone permissions are required. The app will prompt on first use.

> **Also from the author:** [Shiguang 拾光](https://shiguang.lzhgus.com/), a Mac photo viewer that shrinks photos with no visible difference. Free to try.

---

## Sponsors

<p align="center">
  <a href="https://www.infistar.cc/register?aff=XSJXPGN2&ref_source=link">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset=".github/assets/sponsors/infistar-en-dark.png" />
      <img src=".github/assets/sponsors/infistar-en-light.png" alt="Infistar.cc (Sponsored)" />
    </picture>
  </a>
  <br />
  <sub>Sponsored</sub>
</p>

---

## Why Open Source?

Every macOS screenshot tool worth using costs money — CleanShot X is $29, Cap is $58. They're excellent apps, but a core productivity feature shouldn't be locked behind a paywall.

Capso is our answer: a **fully native, feature-complete alternative** that's free forever, built in the open, and architected so the underlying pieces (CaptureKit, AnnotationKit, OCRKit…) are reusable SPM packages you can drop into your own app.

Capso exists to give back to the macOS community and to show what a modern, modular Swift 6 app can look like.

---

## Features

### Smart Screenshot and Smart Recording

New installations enable two global shortcuts. **⌥⇧1** opens Smart Screenshot and **⌥⇧2** opens Smart Recording. In either mode, click a window, drag to select an area, or press **F** for the display under the pointer.

Upgrades preserve existing shortcuts, including custom and disabled bindings. To adopt the new defaults, confirm **Settings → Shortcuts → Use Two Shortcuts…**. This replaces your global bindings and keeps the manual subtitle shortcut. You can assign individual actions under **Advanced Shortcuts**.

- **Selection toolbar** — Press Return to copy, **⌘S** to save, or **Esc** to cancel. Choose **Long Capture** to scroll or capture subtitles in the same selection. **More** includes translation, a self-timer and Record Selection.
- **Quick Screenshot** — Enable this under **Settings → Screenshots** to copy immediately. Hold **⌘** when releasing the mouse to show the toolbar.
- **Adjustable selection** — resize or move the capture area before committing, with dimmed surroundings and a bright selected region
- **Aspect-ratio and fixed-size presets** — quickly switch between Freeform, 1:1, 4:3, 16:9, and custom sizes in screen points (pt)
- **Inline annotation** — draw arrows, shapes, text, highlights, and pixelation directly on the captured area before saving or copying

### Screenshots
- **Area capture** — drag to select an area and see its dimensions. Press **R** to cycle through presets such as 1:1, 16:9, 1920 × 1080 pt and your own sizes.
- **Fullscreen capture** — one-click full screen
- **Window capture** — click any window to capture
- **Scrolling capture** — select an area and choose **Long Capture → Scrolling Capture**. Click **Start Capture** and scroll down slowly. Toggle the side preview from the toolbar. Click **Done** to keep the image or press Esc to cancel.
- **Quick Access** — floating preview with copy, save, annotate, OCR, pin, and a dedicated drag handle for sending the fresh screenshot to other apps without saving first

### Subtitle Capture

Capso keeps the whole first frame and stacks the original pixels from each new subtitle strip below it.

<p align="center">
  <img src=".github/assets/smart-capture/subtitle-region.png" alt="A subtitle strip selected directly over the player, with the first frame in the side preview and the Start Capture button below" width="600">
</p>

- **On screen** — Select the picture in your player with Smart Screenshot and choose **Long Capture → Subtitle Capture**. Drag over the subtitles and adjust the top and bottom edges. Choose **Manual** or **Automatic** on the same floating toolbar used for scrolling capture. Click **Start Capture** to return control to your player.
- **Manual** — Click **Append Subtitle** for each new line or press **⌥⇧↩** while the player has focus. To change the strip, click the crop icon, adjust the edges, and click **Apply**.
- **Automatic** — On-device OCR follows playback, skipping blanks and consecutive repeats. Pause, resume, switch to manual, or click **Done** at any time.
- **Review and save** — Toggle the side preview from the toolbar. In manual mode or while paused, select a strip to move or delete it. Open **…** to copy, save a PNG, or retake the first frame before adding any strips. Click **Done** to apply your usual screenshot actions.

**Local movies** open in a separate editor from **More Capture Tools → Subtitle Capture → Open Video…** in the menu bar. Press Space to play or pause, use the arrow keys to step through frames, and press Return to append a strip manually. In automatic mode, click **Start Scan** to sample about three frames per second from the current position.

OCR reads visible text. For external subtitle tracks, enable them in your player and capture its screen area. Brief, blurred or stylized captions can be missed. Images are limited to 30,000 pixels in height and 64 megapixels overall. Save longer sequences in sections.

### Screen Recording

<p align="center">
  <img src=".github/assets/smart-capture/recording.png" alt="Smart Recording with MP4, original size, 30 fps and direct save selected" width="468">
</p>

Choose a format, size and frame rate after selecting the target. The toolbar shows the expected output size. Capso preserves the aspect ratio and never upscales a smaller selection. Press Return to record with the current settings or **⌥↩** to record a GIF. Capso remembers size and frame rate separately for each format.

- **MP4** — Original size, 4K, 1080p or 720p at up to 15, 24, 30 or 60 fps. Static scenes may use fewer frames.
- **GIF** — Limit the longer edge to 1920, 1080 or 720 pixels at 10, 15, 20 or 25 fps. GIF recording skips audio and reduces the frame rate for long clips to stay within 600 frames.
- **After Recording** — Show a preview, save directly to the export folder or open the editor. A failed direct save leaves the preview open for retry.
- **Webcam PiP** — 4 shapes (circle, square, portrait, landscape), drag-resize, snap-to-corners, and restart recording without losing your PiP placement or size
- **Camera presentation mode** — click PiP to expand fullscreen, click again to restore
- **System audio + microphone** capture
- **Recording controls** — pause, stop, restart, delete, timer
- **Automatic clipboard copy** — optionally export the finished recording as an MP4 or GIF file ready to paste
- **Countdown overlay** — 3-2-1 before recording starts
- **Export quality presets** — Maximum, Social, Web
- **Recording editor** — trim, zoom suggestions, cursor smoothing, background styling, and MP4/GIF export in one flow
- **Live composited preview** — see zoom, cursor, and background changes before export

### Annotation Editor
- Arrow, rectangle, ellipse, text, freehand drawing, pixelate/blur, crop
- Highlighter and counter (numbered markers) tools
- Color picker, stroke controls, undo/redo
- **Inline edit mode** — annotate an area capture in place without first saving the original screenshot
- **Screenshot beautification** — background color, padding, rounded corners, shadow

### OCR (Text Recognition)
- **Instant OCR** — select area, text copied to clipboard
- **Visual OCR** — highlighted text regions, click to select individual blocks

### Translation
- **Capture & Translate** — select any screen area, extract text with OCR, and show translated text in a floating card
- **Flexible language controls** — change the target language from the result card, pin it above other windows, or launch translation from Quick Access

### More
- **Pin to Screen** — float screenshots as always-on-top windows with lock/click-through mode
- **Global keyboard shortcuts** — fully configurable
- **Preferences** — comprehensive settings with Apple Liquid Glass design
- **Localization** — English, Simplified Chinese, Traditional Chinese, Japanese, Korean, German, French, Spanish, Italian, Brazilian Portuguese, Russian, Turkish

### Cloud Sharing (Optional)
- **Bring-your-own storage** — point Capso at your own Cloudflare R2 bucket; we never run a hosted service
- **One-click upload** — After configuring Cloud Share, choose **More → Share to Cloud** in Smart Screenshot or click the cloud icon in Quick Access.
- **Setup wizard** in Preferences → Cloud Share — 5-minute guided R2 configuration, with Test Connection and Reset
- **Zero project cost** — your captures, your storage, your bill (R2 has 10 GB free + zero egress fees)
- Future provider support: Backblaze B2, AWS S3, generic S3-compatible — coming in a future release

<p align="center">
  <img src=".github/assets/annotation.jpeg" alt="Annotation Editor" width="600"><br>
  <em>Annotation editor with drawing tools, counters, and markers</em>
</p>

<p align="center">
  <img src=".github/assets/beautify.jpeg" alt="Screenshot Beautification" width="600"><br>
  <em>Screenshot beautification — background, padding, corners, shadow</em>
</p>

<p align="center">
  <img src=".github/assets/recording-pip.jpeg" alt="Screen Recording with Webcam PiP" width="600"><br>
  <em>Screen recording with webcam PiP and GIF/Video options</em>
</p>

<p align="center">
  <img src=".github/assets/smart-capture/subtitle-preview.png" alt="The video remains visible beside a preview with two appended subtitle strips" width="600"><br>
  <em>Screen capture keeps the player accessible while you append subtitles and review the image</em>
</p>

<p align="center">
  <img src=".github/assets/subtitle-capture.png" alt="A selected subtitle strip beside the full first frame and two appended lines" width="600"><br>
  <em>The local movie editor previews the full first frame and the appended subtitle strips</em>
</p>

## Comparison

| | CleanShot X | Shottr | Cap | **Capso** |
|---|---|---|---|---|
| Screenshots | Full | Full | Basic | **Full** |
| All-in-One HUD | Yes | No | No | **Yes** |
| Recording | Video + GIF | No | Video + GIF | **Video + GIF** |
| Webcam PiP | Yes | No | Yes | **Yes (4 shapes)** |
| OCR | Yes | Yes | No | **Yes** |
| Annotation | Advanced | Advanced | Basic | **Advanced** |
| Pin to Screen | Yes | Yes | No | **Yes** |
| Beautification | Yes | No | Yes | **Yes** |
| Native Swift | Yes | Yes | No (Tauri) | **Yes (Swift 6)** |
| Open Source | No | No | Partial | **Yes** |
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

Capso uses a modular SPM (Swift Package Manager) architecture. The app is a thin SwiftUI + AppKit shell; all core capabilities live in 11 independent packages.

```
Capso/
├── App/                     # Main app target (thin shell)
│   ├── CapsoApp.swift       # @main entry point
│   ├── MenuBar/             # Menu bar controller
│   ├── Capture/             # Capture overlay, All-in-One HUD, pinned screenshots
│   ├── SubtitleCapture/     # Manual and automatic subtitle screenshot panel & view
│   ├── Recording/           # Recording coordinator, controls, toolbar
│   ├── Editor/              # Recording editor, timeline, preview, export UI
│   ├── Camera/              # Webcam PiP window
│   ├── AnnotationEditor/    # Annotation editor, inline annotation + beautify
│   ├── OCR/                 # OCR coordinator, overlay, toast
│   ├── Translation/         # Capture translation flow and result card
│   ├── QuickAccess/         # Floating preview window
│   ├── Preferences/         # Settings window
│   └── Support/             # Shared app-level helpers (shortcuts, window drag, localized errors)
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

- Spotlight, magnifier, ruler, image overlay annotation tools
- Emoji support and custom fonts in text annotations
- URL scheme API for automation
- Raycast / Shortcuts integration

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
  <sub>Also credited as co-author: <a href="https://github.com/thanhthai3010">@thanhthai3010</a></sub>
</p>

<p align="center">
  <sub><a href="./CONTRIBUTING.md">Join them</a> and help make Capso better.</sub>
</p>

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
  <sub>More Mac apps by the author: <a href="https://shiguang.lzhgus.com/">Shiguang</a> · <a href="https://github.com/lzhgus/menubloom">Menubloom</a> · <a href="https://github.com/lzhgus/agent-kanban">Agent Kanban</a></sub>
</p>
