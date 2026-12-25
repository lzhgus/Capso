import SwiftUI

struct PreferencesColorToken: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let opacity: Double

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: opacity)
    }

    static func white(_ opacity: Double) -> Self {
        Self(red: 1, green: 1, blue: 1, opacity: opacity)
    }

    /// Cool dark slate (`rgba(41, 45, 58, opacity)`) for light-mode hairlines and selection tints.
    static func slate(_ opacity: Double) -> Self {
        Self(red: 41.0 / 255.0, green: 45.0 / 255.0, blue: 58.0 / 255.0, opacity: opacity)
    }

    static let clear = Self(red: 0, green: 0, blue: 0, opacity: 0)
}

struct PreferencesGlassPalette: Equatable, Sendable {
    let cardFill: PreferencesColorToken
    let cardStroke: PreferencesColorToken
    let cardGlassTint: PreferencesColorToken
    let cardGlassStroke: PreferencesColorToken
    let sidebarBackground: PreferencesColorToken
    let divider: PreferencesColorToken
    let sidebarSelectedFill: PreferencesColorToken
    let sidebarHoverFill: PreferencesColorToken
    let sidebarGlassSelectedBase: PreferencesColorToken
    let sidebarGlassHoverBase: PreferencesColorToken
    let sidebarGlassSelectedTint: PreferencesColorToken
    let sidebarGlassHoverTint: PreferencesColorToken
    let actionFill: PreferencesColorToken
    let actionHoverFill: PreferencesColorToken
    let actionStroke: PreferencesColorToken
    let actionGlassBase: PreferencesColorToken
    let actionGlassHoverBase: PreferencesColorToken
    let actionGlassTint: PreferencesColorToken
    let actionGlassHoverTint: PreferencesColorToken
    let actionGlassStroke: PreferencesColorToken

    static let dark = Self(
        cardFill: .white(0.04),
        cardStroke: .white(0.08),
        cardGlassTint: .white(0.04),
        cardGlassStroke: .white(0.10),
        sidebarBackground: .white(0.04),
        divider: .white(0.06),
        sidebarSelectedFill: .white(0.12),
        sidebarHoverFill: .white(0.08),
        sidebarGlassSelectedBase: .white(0.06),
        sidebarGlassHoverBase: .white(0.03),
        sidebarGlassSelectedTint: .white(0.08),
        sidebarGlassHoverTint: .white(0.04),
        actionFill: .white(0.05),
        actionHoverFill: .white(0.10),
        actionStroke: .white(0.12),
        actionGlassBase: .white(0.025),
        actionGlassHoverBase: .white(0.05),
        actionGlassTint: .white(0.05),
        actionGlassHoverTint: .white(0.05),
        actionGlassStroke: .white(0.10)
    )

    static let light = Self(
        cardFill: .white(0.56),
        cardStroke: .slate(0.10),
        cardGlassTint: .white(0.56),
        cardGlassStroke: .slate(0.10),
        sidebarBackground: .slate(0.035),
        divider: .slate(0.10),
        sidebarSelectedFill: .slate(0.10),
        sidebarHoverFill: .slate(0.055),
        sidebarGlassSelectedBase: .slate(0.08),
        sidebarGlassHoverBase: .slate(0.04),
        sidebarGlassSelectedTint: .slate(0.10),
        sidebarGlassHoverTint: .slate(0.05),
        actionFill: .white(0.56),
        actionHoverFill: .slate(0.08),
        actionStroke: .slate(0.10),
        actionGlassBase: .white(0.45),
        actionGlassHoverBase: .slate(0.08),
        actionGlassTint: .white(0.45),
        actionGlassHoverTint: .slate(0.08),
        actionGlassStroke: .slate(0.10)
    )

    static func forScheme(_ colorScheme: ColorScheme) -> Self {
        colorScheme == .dark ? .dark : .light
    }

    func sidebarFill(isSelected: Bool, isHovered: Bool) -> PreferencesColorToken {
        isSelected ? sidebarSelectedFill : (isHovered ? sidebarHoverFill : .clear)
    }

    func sidebarGlassBase(isSelected: Bool) -> PreferencesColorToken {
        isSelected ? sidebarGlassSelectedBase : sidebarGlassHoverBase
    }

    func sidebarGlassTint(isSelected: Bool) -> PreferencesColorToken {
        isSelected ? sidebarGlassSelectedTint : sidebarGlassHoverTint
    }
}

/// Constrains vertical height proposals even inside an outer `ScrollView` (where the parent
/// proposes `height == nil`), so `ViewThatFits` reliably switches to an inner scrollable view
/// once long provider diagnostics exceed `maxHeight`.
private struct BoundedHeightProposalLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let boundedHeight = min(proposal.height ?? maxHeight, maxHeight)
        let size = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: boundedHeight))
        return CGSize(width: size.width, height: min(size.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// Renders verbatim provider diagnostics at natural height when short, or inside a vertically
/// scrollable box capped at `maxHeight` when long HTML/XML responses would otherwise blow out
/// an inline failure card.
struct PreferencesBoundedErrorText: View {
    let text: String
    var maxHeight: CGFloat = 88

    var body: some View {
        BoundedHeightProposalLayout(maxHeight: maxHeight) {
            ViewThatFits(in: .vertical) {
                detailText
                ScrollView(.vertical, showsIndicators: true) {
                    detailText
                }
                .frame(height: maxHeight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var detailText: some View {
        Text(verbatim: text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PreferencesGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let palette = PreferencesGlassPalette.forScheme(colorScheme)

#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.tint(palette.cardGlassTint.color), in: shape)
                .overlay(
                    shape.stroke(palette.cardGlassStroke.color, lineWidth: 0.5)
                )
        } else {
            content
                .background(palette.cardFill.color, in: shape)
                .overlay(
                    shape.stroke(palette.cardStroke.color, lineWidth: 0.5)
                )
        }
#else
        content
            .background(palette.cardFill.color, in: shape)
            .overlay(
                shape.stroke(palette.cardStroke.color, lineWidth: 0.5)
            )
#endif
    }
}

private struct PreferencesSidebarSelectionModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let isSelected: Bool
    let isHovered: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let palette = PreferencesGlassPalette.forScheme(colorScheme)

#if compiler(>=6.2)
        if #available(macOS 26.0, *), isSelected || isHovered {
            content
                .background(
                    shape.fill(palette.sidebarGlassBase(isSelected: isSelected).color)
                )
                .glassEffect(
                    .regular.tint(palette.sidebarGlassTint(isSelected: isSelected).color).interactive(),
                    in: shape
                )
        } else {
            content
                .background(
                    shape.fill(palette.sidebarFill(isSelected: isSelected, isHovered: isHovered).color)
                )
        }
#else
        content
            .background(
                shape.fill(palette.sidebarFill(isSelected: isSelected, isHovered: isHovered).color)
            )
#endif
    }
}

private struct PreferencesGlassActionModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let isHovered: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        let palette = PreferencesGlassPalette.forScheme(colorScheme)

#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .background(
                    shape.fill((isHovered ? palette.actionGlassHoverBase : palette.actionGlassBase).color)
                )
                .glassEffect(
                    .regular.tint((isHovered ? palette.actionGlassHoverTint : palette.actionGlassTint).color).interactive(),
                    in: shape
                )
                .overlay(
                    shape.stroke(palette.actionGlassStroke.color, lineWidth: 0.5)
                )
        } else {
            content
                .background(
                    shape.fill((isHovered ? palette.actionHoverFill : palette.actionFill).color)
                )
                .overlay(
                    shape.stroke(palette.actionStroke.color, lineWidth: 0.5)
                )
        }
#else
        content
            .background(
                shape.fill((isHovered ? palette.actionHoverFill : palette.actionFill).color)
            )
            .overlay(
                shape.stroke(palette.actionStroke.color, lineWidth: 0.5)
            )
#endif
    }
}

extension View {
    func preferencesGlassCard(cornerRadius: CGFloat = 8) -> some View {
        modifier(PreferencesGlassCardModifier(cornerRadius: cornerRadius))
    }

    func preferencesSidebarSelectionBackground(isSelected: Bool, isHovered: Bool) -> some View {
        modifier(PreferencesSidebarSelectionModifier(isSelected: isSelected, isHovered: isHovered))
    }

    func preferencesGlassActionBackground(isHovered: Bool) -> some View {
        modifier(PreferencesGlassActionModifier(isHovered: isHovered))
    }
}
