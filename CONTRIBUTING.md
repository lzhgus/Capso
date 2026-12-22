# Contributing to Capso

Thanks for your interest in contributing to Capso! This document covers the development setup and contribution guidelines.

## Development Setup

### Requirements

- macOS 15.0+ (Sequoia)
- Xcode 16+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Swift 6.0+

### Getting Started

```bash
git clone https://github.com/lzhgus/Capso.git
cd Capso
xcodegen generate
open Capso.xcodeproj
```

Build and run with `Cmd+R` in Xcode. The app requires screen recording, camera, and microphone permissions.

### Running Tests

Each SPM package has independent tests:

```bash
swift test --package-path Packages/SharedKit
swift test --package-path Packages/AnnotationKit
swift test --package-path Packages/CameraKit
swift test --package-path Packages/CaptureKit
swift test --package-path Packages/EditorKit
swift test --package-path Packages/EffectsKit
swift test --package-path Packages/ExportKit
swift test --package-path Packages/MotionKit
swift test --package-path Packages/OCRKit
swift test --package-path Packages/RecordingKit
swift test --package-path Packages/ShareKit
swift test --package-path Packages/SpeechKit
swift test --package-path Packages/TranslationKit
```

Or run the static guardrails and all 13 packages in one command:

```bash
.github/scripts/verify.sh          # guardrails + all 13 Swift packages
.github/scripts/verify.sh --app    # also runs CapsoTests via xcodebuild
```

Enable the repo pre-commit hook locally to catch missing localizations and panel/tap guardrails before committing:

```bash
git config core.hooksPath .githooks
```

Or run all tests via Xcode:

```bash
xcodebuild test -project Capso.xcodeproj -scheme Capso
```

In a fresh `git worktree`, run `xcodegen generate` first (or use `.github/scripts/verify.sh --app`), because `Capso.xcodeproj` is gitignored and generated locally.

### Project Structure

Capso uses a modular architecture with 13 independent SPM packages. See [README.md](README.md#architecture) for the full breakdown.

**Key convention:** The `App/` target is a thin shell. Business logic belongs in the appropriate package under `Packages/`.

## Code Style

- **Swift 6.0 strict concurrency** is enforced. All UI coordinators are `@MainActor`.
- **Deterministic guardrails** run via `python3 .github/scripts/check_guardrails.py` (CI + `.githooks/pre-commit`) covering 12-locale `.xcstrings` parity, `Info.plist` usage-description coverage, unused local package dependencies, `CGEvent` tap recovery, and `NSPanel` SwiftUI sizing. Edit `App/Resources/*.xcstrings` in place rather than re-dumping with ASCII-sorted JSON (Xcode sorts string catalogs case-insensitively). No Swift style formatter is configured; follow existing code patterns.
- Use `@preconcurrency import` for frameworks that haven't adopted Sendable.
- Types crossing actor boundaries must conform to `Sendable`.
- Prefer SwiftUI for new UI; use AppKit (`NSPanel`, `NSWindow`) for overlays and system-level UI.

## Making Changes

### Before You Start

1. Check [open issues](../../issues) for existing discussion
2. For large changes, open an issue first to discuss the approach
3. For small fixes (typos, bugs), feel free to submit a PR directly

### Pull Request Process

1. Fork the repository
2. Create a feature branch: `git checkout -b feature/your-feature`
3. Make your changes
4. Run `xcodegen generate` if you modified `project.yml` or added/removed source files
5. Build successfully: `xcodebuild -project Capso.xcodeproj -scheme Capso build`
6. Run relevant package tests
7. Submit a PR with a clear description of what changed and why

### PR Guidelines

- Keep PRs focused — one feature or fix per PR
- Include screenshots/GIFs for UI changes
- Update relevant comments if behavior changes
- Don't mix refactoring with feature work

## Good First Issues

Look for issues labeled [`good first issue`](../../labels/good%20first%20issue) — these are designed to be approachable for new contributors.

Some areas that are particularly welcoming:
- Adding new annotation tools (see `Packages/AnnotationKit/`)
- Improving localization across the 12 shipped locales in `App/Resources/*.xcstrings`
- Writing tests for existing packages
- UI polish and accessibility improvements

## Architecture Notes

When adding features, consider which layer it belongs to:

| Layer | Location | Purpose |
|-------|----------|---------|
| Package | `Packages/[Kit]/` | Core logic, testable, no UI dependencies |
| Coordinator | `App/Sources/[Feature]/` | Orchestrates UI flow, owns windows/panels |
| View | `App/Sources/[Feature]/` | SwiftUI views and AppKit NSViews |

Packages follow a strict layered acyclic dependency graph (cycles are strictly prohibited; packages may also depend on system frameworks):

- **Tier 0 — Base kits:** `SharedKit`, `OCRKit`, `CameraKit`, `ShareKit` (zero internal package dependencies)
- **Tier 1 — Foundation kits:** `EffectsKit` → `SharedKit`
- **Tier 2 — Core feature kits:** `EditorKit` (→ `EffectsKit`), `TranslationKit` (→ `SharedKit`, `OCRKit`), `RecordingKit` (→ `SharedKit`), `CaptureKit` (→ `SharedKit`), `AnnotationKit` (→ `SharedKit`)
- **Tier 3 — Composite feature kits:**
  - `ExportKit` → `SharedKit`, `EditorKit`
  - `SpeechKit` → `EditorKit`, `TranslationKit`
  - `MotionKit` → `EditorKit`

Dependencies must flow strictly downward through these tiers (Tier 3 → Tier 2 → Tier 1 → Tier 0). Never introduce circular or upward dependencies between packages.

## License

By contributing, you agree that your contributions will be licensed under the same [MIT License](LICENSE) that covers the project.
