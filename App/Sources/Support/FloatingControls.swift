import AppKit
import SwiftUI

extension NSColor {
    static let recoveryWarning = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 1, green: 148/255, blue: 0, alpha: 1)
        }
        return NSColor(srgbRed: 199/255, green: 102/255, blue: 0, alpha: 1)
    }

    static let floatingChromeInk = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor.white.withAlphaComponent(0.94)
        }
        return NSColor(srgbRed: 54/255, green: 60/255, blue: 68/255, alpha: 1)
    }

    static let floatingChromeFill = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 34/255, green: 36/255, blue: 40/255, alpha: 0.84)
        }
        return NSColor.white.withAlphaComponent(0.93)
    }

    static let floatingChromeHoverFill = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 48/255, green: 51/255, blue: 56/255, alpha: 0.94)
        }
        return NSColor.white
    }

    static let floatingChromeBorder = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor.white.withAlphaComponent(0.20)
        }
        return NSColor.black.withAlphaComponent(0.14)
    }
}

struct FloatingCloseButton: View {
    var label = String(localized: "Close")
    var hitSize: CGFloat = 24
    var circleSize: CGFloat = 24
    var overImage = false
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        let dark = scheme == .dark
        let ink = Color(red: 54/255, green: 60/255, blue: 68/255)
        let fill: Color = if dark && overImage {
            Color(red: 34/255, green: 36/255, blue: 40/255).opacity(hovered ? 0.94 : 0.84)
        } else if dark {
            Color.white.opacity(hovered ? 0.21 : 0.12)
        } else {
            Color.white.opacity(hovered ? 1 : 0.93)
        }

        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: circleSize >= 30 ? 14 : 12, weight: .semibold))
                .foregroundStyle(dark ? .white : ink)
                .frame(width: circleSize, height: circleSize)
                .background(fill, in: Circle())
                .overlay(Circle().strokeBorder(dark ? .white.opacity(0.18) : .black.opacity(0.14), lineWidth: 0.5))
                .shadow(color: .black.opacity(dark ? (overImage ? 0.30 : 0) : 0.12), radius: 2, y: 1)
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

/// Dark-mode-adaptive AppKit circular chrome button matching `FloatingCloseButton`
/// while preserving native `NSButton` focus rings and keyboard Tab/Space handling.
@MainActor
final class FloatingChromeButton: NSButton {
    private var isHovered = false
    var customTintColor: NSColor? {
        didSet { updateAppearanceColors() }
    }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds }
    override var wantsUpdateLayer: Bool { true }

    override func drawFocusRingMask() {
        NSBezierPath(ovalIn: bounds).fill()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .circular
        isBordered = false
        focusRingType = .exterior
        wantsLayer = true
        layer?.cornerRadius = min(frameRect.width, frameRect.height) / 2
        layer?.borderWidth = 0.5
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        ))
        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    override func updateLayer() {
        super.updateLayer()
        updateAppearanceColors()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearanceColors()
    }

    func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill = isHovered ? NSColor.floatingChromeHoverFill : NSColor.floatingChromeFill
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = NSColor.floatingChromeBorder.cgColor
            contentTintColor = customTintColor ?? NSColor.floatingChromeInk
        }
    }
}

struct RecoveryButtonStyle: ButtonStyle {
    var primary = true
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11 : 13, weight: primary ? .medium : .regular))
            .foregroundStyle(primary ? Color.white : Color.primary)
            .padding(.horizontal, compact ? 7 : 12)
            .frame(minHeight: compact ? 23 : 24)
            .background(primary ? Color.blue : Color.primary.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct FailureReason: View {
    let message: String
    var alignment: TextAlignment = .leading

    var body: some View {
        let detail = Text(verbatim: message)
            .multilineTextAlignment(alignment)
            .fixedSize(horizontal: false, vertical: true)
        ViewThatFits(in: .vertical) {
            detail
            ScrollView { detail.frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading) }
        }
    }
}
