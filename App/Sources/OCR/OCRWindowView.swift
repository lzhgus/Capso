import OCRKit
import SwiftUI

@MainActor
@Observable
final class OCRSession {
    enum State: Equatable {
        case recognizing
        case ready
        case empty
        case failed(String)
    }

    var state: State = .recognizing
    private(set) var regions: [TextRegion] = []
    private(set) var links: [OCRContent.Link] = []
    var text = ""
    @ObservationIgnored var onCopy: ((String) -> Void)?
    @ObservationIgnored var onTranslate: ((String) -> Void)?
    @ObservationIgnored var onRetry: (() -> Void)?
    @ObservationIgnored var onOpen: ((URL) -> Void)?

    var canCopy: Bool { state == .ready && !text.isEmpty }
    var canTranslate: Bool {
        state == .ready
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && onTranslate != nil
    }

    func copy() {
        guard canCopy else { return }
        onCopy?(text)
    }

    func translate() {
        guard canTranslate else { return }
        onTranslate?(text)
    }

    func retry() {
        guard case .failed = state else { return }
        state = .recognizing
        onRetry?()
    }

    func open(_ link: OCRContent.Link) {
        guard links.contains(where: { $0.url == link.url }) else { return }
        onOpen?(link.url)
    }

    func display(_ regions: [TextRegion], separator: String, detectLinks: Bool) {
        self.regions = regions
        text = OCRContent.joinedText(regions, separator: separator)
        links = OCRContent.links(in: regions, detectLinks: detectLinks)
        state = text.isEmpty ? .empty : .ready
    }
}

struct OCRWindowView: View {
    let image: CGImage
    let session: OCRSession

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                OCRSourceImage(image: image, regions: session.regions)
                    .frame(width: floor(proxy.size.width / 2))
                Divider()
                result(compact: proxy.size.width <= 670)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.regularMaterial)
            }
        }
    }

    @ViewBuilder private func result(compact: Bool) -> some View {
        switch session.state {
        case .recognizing:
            ProgressView("Recognizing text…")
        case .ready:
            OCRTranscript(session: session, compact: compact)
                .background(PaperTextEditor.background(for: scheme))
        case .empty:
            ContentUnavailableView("No text detected", systemImage: "text.viewfinder")
        case .failed(let message):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 26))
                    .foregroundStyle(Color(nsColor: .recoveryWarning))
                    .accessibilityHidden(true)
                FailureReason(message: message, alignment: .center)
                Button("Retry", action: session.retry)
                    .buttonStyle(RecoveryButtonStyle())
            }
            .padding(24)
        }
    }
}

private struct OCRSourceImage: View {
    let image: CGImage
    let regions: [TextRegion]

    var body: some View {
        GeometryReader { proxy in
            let scale = min(proxy.size.width / CGFloat(image.width), proxy.size.height / CGFloat(image.height))
            Image(decorative: image, scale: 1)
                .resizable()
                .frame(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                .overlay {
                    Canvas { context, _ in
                        var outlines = Path()
                        let transform = CGAffineTransform(scaleX: scale, y: scale)
                        for region in regions {
                            outlines.addRoundedRect(
                                in: region.boundingBox.applying(transform),
                                cornerSize: CGSize(width: 3, height: 3)
                            )
                        }
                        context.stroke(outlines, with: .color(.blue.opacity(0.55)), lineWidth: 1)
                    }
                }
                .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
        .background(.primary.opacity(0.04))
        .allowsHitTesting(false)
    }
}

private struct OCRTranscript: View {
    let session: OCRSession
    let compact: Bool

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { title; Spacer(); counts }
                VStack(alignment: .leading, spacing: 3) { title; counts }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            PaperTextEditor(initialText: session.text, label: String(localized: "Recognized Text"), compact: compact) {
                session.text = $0
            }
            .padding(.horizontal, compact ? 12 : 15)
            .padding(.top, 1)
            .padding(.bottom, compact ? 14 : 16)
            if !session.links.isEmpty {
                linkActions
            }
            HStack(spacing: 10) {
                if session.onTranslate != nil {
                    Button(action: session.translate) {
                        Label("Translate", systemImage: "character.bubble")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!session.canTranslate)
                    .help(String(localized: "Translate") + " (⌘T)")
                    Text(verbatim: "⌘T")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Spacer()
                Text(verbatim: "⌘↩")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Button(action: session.copy) {
                    Label("Copy & Close", systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!session.canCopy)
                .help(String(localized: "Copy & Close") + " (⌘↩)")
            }
            .padding(12)
        }
    }

    private var title: some View {
        Text("Recognized Text").font(.headline)
    }

    private var counts: some View {
        Text("\(session.regions.count) regions · \(session.text.count) chars")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    private var linkActions: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 8) {
                ForEach(session.links) { link in
                    Button {
                        session.open(link)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: link.isQRCode ? "qrcode" : "link")
                            Text(verbatim: link.url.absoluteString)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 186)
                            Image(systemName: "arrow.up.right")
                                .font(.caption2)
                        }
                        .font(.callout)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .help(link.url.absoluteString)
                    .accessibilityLabel(link.isQRCode ? Text("QR Code") : Text("Open Link"))
                    .accessibilityValue(Text(verbatim: link.url.absoluteString))
                }
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 28)
        .padding(.bottom, 10)
    }
}
