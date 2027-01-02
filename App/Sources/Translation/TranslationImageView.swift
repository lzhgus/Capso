import SwiftUI
import TranslationKit

@MainActor
@Observable
final class TranslationImageControls {
    var showsOriginal = false {
        didSet { detailID = nil }
    }
    var pinned = false {
        didSet { if pinned != oldValue { pinChanged?() } }
    }
    @ObservationIgnored var pinChanged: (() -> Void)?
    @ObservationIgnored weak var detailHost: NSView?
    var detailWindow: NSWindow? { detailID == nil ? nil : detailHost?.window }
    private(set) var detailID: Int?

    func showDetail(id: Int, truncated: Bool) {
        guard truncated, !showsOriginal else { return }
        detailID = id
    }

    func dismissDetail() { detailID = nil }

    func shouldDismissOnOutsideClick(capturing: Bool) -> Bool {
        !pinned && !capturing
    }

    static func mayShowToolbar(recording: Bool, capturing: Bool) -> Bool {
        !recording && !capturing
    }
}

// SwiftUI can host the popover in a separate key window. Track that
// specific window instead of treating every local key event as ours.
private struct TranslationDetailHost: NSViewRepresentable {
    let controls: TranslationImageControls

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        controls.detailHost = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

struct TranslationImageView: View {
    let model: ImageTranslation
    let controls: TranslationImageControls
    let onMove: () -> Void

    var body: some View {
        GeometryReader { proxy in
            if let result = model.result, let original = model.original {
                Image(decorative: controls.showsOriginal ? original : result.image, scale: model.scale)
                    .resizable()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .accessibilityHidden(true)
                if !controls.showsOriginal {
                    ForEach(result.layout.placements, id: \.block.id) { item in
                        let box = TranslationImageGeometry.project(
                            item.frame, from: result.layout.bounds.size, to: proxy.size
                        )
                        block(item)
                            .frame(width: box.width, height: box.height)
                            .position(x: box.midX, y: box.midY)
                    }
                }
            }
        }
        .overlay(Rectangle().strokeBorder(Color.accentColor, lineWidth: 1).allowsHitTesting(false))
        .onContinuousHover { phase in
            if case .active = phase { onMove() }
        }
    }

    @ViewBuilder
    private func block(_ item: InPlaceLayout.Placement) -> some View {
        let id = item.block.id
        let label = Text(verbatim: item.block.text)
        if item.isTruncated {
            Button {
                controls.showDetail(id: id, truncated: item.isTruncated)
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .popover(isPresented: Binding(
                get: { controls.detailID == id },
                set: { if !$0, controls.detailID == id { controls.dismissDetail() } }
            )) {
                ScrollView {
                    label.textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .frame(width: 310, height: 140)
                .background(TranslationDetailHost(controls: controls))
            }
        } else {
            Color.clear.accessibilityElement().accessibilityLabel(label)
                .accessibilityAddTraits(.isStaticText)
        }
    }
}

struct TranslationImageToolbar: View {
    let controls: TranslationImageControls
    let copy: () -> Void
    let card: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                segment("Image Original", original: true)
                segment("Image Translation", original: false)
            }
            .padding(2)
            .background(.white.opacity(0.1), in: Capsule())
            Divider().frame(height: 18).padding(.horizontal, 3)
            action("Copy Text", symbol: copied ? "checkmark" : "doc.on.doc") {
                copy()
                copied = true
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.3))
                copied = false
            }
            // Keep the same footprint after pinning, even in languages
            // where the unpin command is much longer.
            action("Pin Image", symbol: controls.pinned ? "pin.fill" : "pin") {
                controls.pinned.toggle()
            }
            .accessibilityLabel(controls.pinned ? "Unpin Image" : "Pin Image")
            .accessibilityAddTraits(controls.pinned ? .isSelected : [])
            .help(controls.pinned ? "Unpin Image" : "Pin Image")
            action("Card", symbol: "rectangle.on.rectangle", perform: card)
        }
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white)
        .padding(6)
        .background(Color(white: 0.10).opacity(0.96), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.14)))
        .environment(\.colorScheme, .dark)
        .fixedSize()
    }

    private func segment(_ text: LocalizedStringKey, original: Bool) -> some View {
        let selected = controls.showsOriginal == original
        return Button { controls.showsOriginal = original } label: {
            Text(text)
                .foregroundStyle(selected ? Color.black : Color.white)
                .padding(.horizontal, 11).frame(height: 24)
                .background(selected ? Color.white : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func action(_ text: LocalizedStringKey, symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 5) {
                Image(systemName: symbol).frame(width: 15)
                Text(text)
            }
                .padding(.horizontal, 9).frame(height: 28)
                .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel(Text(text))
    }
}
