import CaptureKit
import SwiftUI

enum CaptureDimensions {
    static func selection(_ size: CGSize) -> String {
        let dimensions = CaptureSelectionChromeLayout.dimensionText(for: size)
        return String(localized: "Selection \(dimensions) pt")
    }

    static func output(width: Int, height: Int) -> String {
        let dimensions = "\(width) × \(height)"
        return String(localized: "Output \(dimensions) px")
    }
}

extension NSPanel {
    /// AppKit owns the panel size. A root NSHostingView would replace its size limits during layout.
    func installContent<Content: View>(_ host: NSHostingView<Content>) {
        let container = NSView(frame: CGRect(origin: .zero, size: contentLayoutRect.size))
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        contentView = container
    }
}

extension View {
    func captureSurface(radius: CGFloat = 13) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(shape.fill(.thinMaterial))
            .overlay(shape.stroke(Color.white.opacity(0.16), lineWidth: 0.5).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.26), radius: 9, y: 4)
            .environment(\.colorScheme, .dark)
    }
}

struct CaptureIconButton: View {
    let symbol: String
    let title: String
    var shortcut: String?
    var tint = Color.white
    var fill = Color.clear
    var usesFloatingHelp: Bool = true
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    private var helpText: String {
        shortcut.map { "\(title) (\($0))" } ?? title
    }

    var body: some View {
        let button = Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background((isEnabled && hovered) ? Color.white.opacity(0.17) : fill, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if isEnabled, hovered, let shortcut {
                        CaptureShortcutBadge(text: shortcut).offset(x: 4, y: -5)
                    }
                }
                .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovered = isEnabled && $0 }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { hovered = false }
        }
        .accessibilityLabel(Text(title))

        if usesFloatingHelp {
            button.floatingHelp(verbatim: helpText)
        } else {
            button.help(helpText)
        }
    }
}

private struct CaptureShortcutBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.horizontal, 4)
            .frame(height: 14)
            .background(Color.black.opacity(0.72), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The live selection cannot handle Return while the frozen canvas can.
struct SelectionResultActions: View {
    let hasCanvas: Bool
    let onPin: () -> Void
    let onSave: () -> Void
    let onCancel: () -> Void
    let onCopy: () -> Void
    var isUploading: Bool = false
    var onUpload: (() -> Void)? = nil

    @Environment(\.isEnabled) private var isEnabled
    @State private var hoveringCopy = false

    var copyTitle: String {
        hasCanvas ? String(localized: "Copy") : String(localized: "Copy Live Selection")
    }

    var copyHelp: String {
        let shortcuts = hasCanvas ? "⌘C · ⏎ · ⌘⇧C" : "⌘C · ⌘⇧C"
        return hasCanvas ? String(localized: "Copy selected area (\(shortcuts))") : "\(copyTitle) (\(shortcuts))"
    }

    var body: some View {
        HStack(spacing: 2) {
            CaptureIconButton(symbol: "xmark", title: String(localized: "Cancel"), shortcut: "Esc", action: onCancel)

            Rectangle()
                .fill(Color.white.opacity(0.15))
                .frame(width: 1, height: 18)
                .padding(.horizontal, 3)

            CaptureIconButton(symbol: "pin", title: String(localized: "Pin selected area"), shortcut: "⌘P", action: onPin)
            if let onUpload {
                if isUploading {
                    AnnotationToolbarUploadProgress()
                } else {
                    CaptureIconButton(
                        symbol: "icloud.and.arrow.up",
                        title: String(localized: "Upload to Cloud"),
                        shortcut: "⌘U",
                        action: onUpload
                    )
                }
            }
            CaptureIconButton(symbol: "square.and.arrow.down", title: String(localized: "Save selected area"),
                              shortcut: "⌘S", action: onSave)
            Button(action: onCopy) {
                ViewThatFits(in: .horizontal) {
                    Label(copyTitle, systemImage: "doc.on.doc").fixedSize()
                    if !hasCanvas {
                        Label("Copy", systemImage: "doc.on.doc").fixedSize()
                        Image(systemName: "doc.on.doc")
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 32)
                .background(
                    Color.accentColor.opacity((isEnabled && hoveringCopy) ? 0.92 : 1),
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if isEnabled, hoveringCopy { CaptureShortcutBadge(text: "⌘C").offset(x: 4, y: -5) }
                }
                .opacity(isEnabled ? 1 : 0.4)
            }
            .padding(.leading, 3)
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { hoveringCopy = isEnabled && $0 }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { hoveringCopy = false }
            }
            .accessibilityLabel(copyTitle)
            .floatingHelp(verbatim: copyHelp)
        }
    }
}
