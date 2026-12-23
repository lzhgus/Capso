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
    @ObservationIgnored var onRetry: (() -> Void)?
    @ObservationIgnored var onOpen: ((URL) -> Void)?

    var canCopy: Bool { state == .ready && !text.isEmpty }

    func copy() {
        guard canCopy else { return }
        onCopy?(text)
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

    var body: some View {
        HStack(spacing: 0) {
            OCRSourceImage(image: image, regions: session.regions)
            Divider()
            result
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial)
        }
    }

    @ViewBuilder private var result: some View {
        switch session.state {
        case .recognizing:
            ProgressView("Recognizing text…")
        case .ready:
            OCRTranscript(session: session)
        case .empty:
            ContentUnavailableView("No text detected", systemImage: "text.viewfinder")
        case .failed(let message):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                let detail = Text(verbatim: message)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .vertical) {
                    detail
                    ScrollView { detail }
                }
                Button("Retry", action: session.retry)
                    .buttonStyle(.borderedProminent)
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

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { title; Spacer(); counts }
                VStack(alignment: .leading, spacing: 3) { title; counts }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            OCRTextEditor(session: session)
            if !session.links.isEmpty {
                Divider()
                linkActions
            }
            Divider()
            HStack(spacing: 10) {
                Spacer()
                Text(verbatim: "⌘↩")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Button(action: session.copy) {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!session.canCopy)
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
            .padding(.horizontal, 12)
        }
        .frame(height: 46)
    }
}

private struct OCRTextEditor: NSViewRepresentable {
    let session: OCRSession

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = Editor.scrollableTextView()
        let editor = scroll.documentView as! Editor
        editor.font = .systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 12, height: 14)
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.string = session.text
        editor.onEdit = { session.text = $0 }
        editor.setAccessibilityLabel(String(localized: "Recognized Text"))
        return scroll
    }

    // The editor owns subsequent changes, including selection, IME composition and undo.
    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    private final class Editor: NSTextView {
        var onEdit: ((String) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.makeFirstResponder(self)
            setSelectedRange(NSRange(location: string.utf16.count, length: 0))
        }

        override func didChangeText() {
            super.didChangeText()
            onEdit?(string)
        }
    }
}
