import AppKit
import SwiftUI

extension NSColor {
    static let recoveryWarning = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 1, green: 148/255, blue: 0, alpha: 1)
        }
        return NSColor(srgbRed: 199/255, green: 102/255, blue: 0, alpha: 1)
    }
}

struct FloatingCloseButton: View {
    var label = String(localized: "Close")
    var hitSize: CGFloat = 24
    var overImage = false
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        let dark = scheme == .dark && !overImage
        let ink = Color(red: 54/255, green: 60/255, blue: 68/255)
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(dark ? .white : ink)
                .frame(width: 24, height: 24)
                .background(.white.opacity(dark ? (hovered ? 0.21 : 0.12) : (hovered ? 1 : 0.93)), in: Circle())
                .overlay(Circle().strokeBorder(dark ? .white.opacity(0.16) : .black.opacity(0.14), lineWidth: 0.5))
                .shadow(color: .black.opacity(dark ? 0 : 0.12), radius: 2, y: 1)
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(label))
        .help(Text(label))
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
