import AppKit
import SharedKit
import SwiftUI

struct CaptureGuide: Equatable {
    struct Step: Equatable {
        let symbol: String
        let title: String
        let detail: String
    }

    enum TextInput { case capture, image, selection }
    enum RecognitionMode { case instant, visual }

    let title: String
    let shortcut: String?
    let menuItem: String?
    let steps: [Step]

    static func recognition(_ mode: RecognitionMode, shortcut: String? = nil) -> Self {
        let instant = mode == .instant
        return Self(
            title: String(localized: "How to use Text Recognition"),
            shortcut: instant ? shortcut : nil,
            menuItem: instant && shortcut == nil ? String(localized: "Capture Text (OCR)") : nil,
            steps: [
                instant ? selectArea : currentImage,
                Step(symbol: "text.viewfinder", title: String(localized: "Scan & Recognize"),
                     detail: String(localized: "Text is recognized on this Mac.")),
                instant
                    ? Step(symbol: "doc.on.clipboard", title: String(localized: "Auto-Copy"),
                           detail: String(localized: "Recognized text is instantly copied to your clipboard"))
                    : Step(symbol: "hand.tap", title: String(localized: "Copy Text"),
                           detail: String(localized: "Click a text region to copy it, or choose Copy All."))
            ]
        )
    }

    static func translation(
        _ input: TextInput, connection: TranslationConnection, autoCopy: Bool, shortcut: String?
    ) -> Self {
        let first: Step = switch input {
        case .capture: selectArea
        case .image: currentImage
        case .selection:
            Step(symbol: "text.cursor", title: String(localized: "Translate Selected Text"),
                 detail: String(localized: "Capso reads the selected text with Accessibility permission."))
        }
        let processing: Step
        if connection.provider == .apple {
            processing = Step(symbol: "cpu", title: connection.displayName,
                              detail: String(localized: "Translation runs on this Mac."))
        } else if connection.usesCustomEndpoint {
            processing = Step(symbol: "network", title: connection.displayName,
                              detail: String(localized: "Text is sent to the translation endpoint configured in Settings."))
        } else {
            processing = Step(symbol: "cloud", title: connection.displayName,
                              detail: String(localized: "Text is sent to the selected translation service for processing."))
        }
        let menuItem: String? = switch input {
        case .capture: String(localized: "Capture & Translate")
        case .selection: String(localized: "Translate Selected Text")
        case .image: nil
        }
        return Self(
            title: String(localized: "How to use Translate"),
            shortcut: input == .image ? nil : shortcut,
            menuItem: shortcut == nil ? menuItem : nil,
            steps: [
                first,
                processing,
                Step(symbol: autoCopy ? "doc.on.clipboard" : "pin", title: String(localized: "Read or Pin"),
                     detail: autoCopy
                        ? String(localized: "The translation is copied automatically. Pin it to keep it visible.")
                        : String(localized: "Use Copy to copy the translation, or pin it to keep it visible."))
            ]
        )
    }

    private static var selectArea: Step {
        Step(symbol: "rectangle.dashed", title: String(localized: "Select Area"),
             detail: String(localized: "Drag crosshair to select the region containing text"))
    }

    private static var currentImage: Step {
        Step(symbol: "photo", title: String(localized: "Current Screenshot"),
             detail: String(localized: "Capso uses the screenshot you already captured."))
    }
}

extension TranslationProviderKind {
    var captureDisplayName: String {
        switch self {
        case .apple: String(localized: "Apple Translation")
        case .custom: String(localized: "Custom Endpoint")
        default: displayName
        }
    }
}

/// Compare the full route when the guide is accepted. Only its host is safe to display.
struct TranslationConnection: Equatable {
    let provider: TranslationProviderKind
    let endpoint: String

    init(_ provider: TranslationProviderKind, endpoint: String) {
        self.provider = provider
        self.endpoint = provider.resolvedEndpoint(endpoint)
    }

    var usesCustomEndpoint: Bool {
        provider == .custom || endpoint != provider.defaultEndpoint
    }

    var displayName: String {
        guard usesCustomEndpoint else { return provider.captureDisplayName }
        var parts = [provider.captureDisplayName]
        if provider != .custom { parts.append(TranslationProviderKind.custom.captureDisplayName) }
        if let url = URL(string: endpoint), let host = url.host, !host.isEmpty {
            parts.append(host)
        }
        return parts.joined(separator: " · ")
    }

    var summary: String {
        guard usesCustomEndpoint else { return provider.connectionSummary }
        return provider.supportsStreaming ? "Configured endpoint · Streaming" : TranslationProviderKind.custom.connectionSummary
    }
}

struct CaptureGuideView: View {
    let guide: CaptureGuide
    let onCancel: () -> Void
    let onContinue: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(guide.title).font(.title2.bold())
            ForEach(guide.steps.indices, id: \.self) { index in
                let step = guide.steps[index]
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: step.symbol)
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 32, height: 34)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(step.title).font(.headline)
                            if index == 0, let shortcut = guide.shortcut {
                                Text(shortcut)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }
                        if index == 0, let item = guide.menuItem {
                            Text(String(localized: "More Capture Tools") + " › " + item)
                                .font(.callout.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(step.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Continue", action: onContinue).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
final class CaptureGuideWindow: NSPanel {
    var onClose: (() -> Void)?

    init(guide: CaptureGuide, onContinue: @escaping () -> Void) {
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = guide.title
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        let host = NSHostingView(rootView: CaptureGuideView(
            guide: guide, onCancel: { [weak self] in self?.close() }, onContinue: { [weak self] in
                guard let self, isVisible else { return }
                close()
                onContinue()
            }
        ))
        contentView = host
        setContentSize(host.fittingSize)
        center()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    override func close() {
        super.close()
        onClose?()
        onClose = nil
    }
}
