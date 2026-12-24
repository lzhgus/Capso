import AppKit
import SharedKit
import SwiftUI

extension TranslationProviderKind {
    var captureDisplayName: String {
        switch self {
        case .apple: String(localized: "Apple Translation")
        case .custom: String(localized: "Custom Endpoint")
        default: displayName
        }
    }
}

/// Resolved translation provider route. Only the host is safe to display.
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

/// Retired pre-flight guide model kept deprecated for source compatibility.
@available(*, deprecated, message: "Blocking pre-flight CaptureGuide gating has been retired.")
struct CaptureGuide: Equatable {
    struct Step: Equatable {
        let symbol: String
        let title: String
        let detail: String
    }

    enum TextInput { case capture, image, selection }
    enum RecognitionInput { case area, image }

    let title: String
    let shortcut: String?
    let menuItem: String?
    let steps: [Step]

    static func recognition(_ input: RecognitionInput, shortcut: String? = nil) -> Self {
        let isArea = input == .area
        return Self(
            title: String(localized: "How to use Text Recognition"),
            shortcut: isArea ? shortcut : nil,
            menuItem: isArea && shortcut == nil ? String(localized: "Capture Text (OCR)") : nil,
            steps: [
                isArea ? selectArea : currentImage,
                Step(symbol: "text.viewfinder", title: String(localized: "Scan & Recognize"),
                     detail: String(localized: "Text is recognized on this Mac.")),
                Step(symbol: "square.and.pencil", title: String(localized: "Review & Copy"),
                     detail: String(localized: "Review and edit the text, then click Copy."))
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

/// Retired non-blocking compatibility shim. Pre-flight gating is no longer presented
/// before OCR or Translation so cancelling never loses Quick Access captures.
@available(*, deprecated, message: "Blocking pre-flight CaptureGuideWindow has been retired.")
@MainActor
final class CaptureGuideWindow: NSPanel {
    var onClose: (() -> Void)?
    private var continueAction: (() -> Void)?

    init(guide: CaptureGuide, onContinue: @escaping () -> Void) {
        self.continueAction = onContinue
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = guide.title
        hidesOnDeactivate = false
    }

    func show() {
        let action = continueAction
        continueAction = nil
        close()
        action?()
    }

    override func close() {
        super.close()
        onClose?()
        onClose = nil
    }
}
