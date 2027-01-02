import SwiftUI
import OCRKit

struct OCROverlayView: View {
    let image: CGImage
    let regions: [TextRegion]
    @Bindable var document: OCRDocument
    let onTranslate: (String) -> Void
    let onCopyAll: () -> Void

    @State private var copied: TextRegion?
    @State private var dragging = false

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                imagePanel
                Divider()
                textPanel
                    .frame(width: max(320, geometry.size.width * 0.4375))
            }
        }
    }

    private var imagePanel: some View {
        GeometryReader { geo in
            let scale = max(0.001, min(
                (geo.size.width - 32) / CGFloat(image.width),
                (geo.size.height - 32) / CGFloat(image.height), 1
            ))
            ZStack {
                Color(white: 0.12)
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                    .overlay {
                        Canvas { [highlights = document.current.highlights] context, _ in
                            context.scaleBy(x: scale, y: scale)
                            for rect in highlights {
                                context.fill(Path(rect), with: .color(.blue.opacity(0.3)))
                            }
                            if let copied {
                                context.fill(Path(copied.boundingBox), with: .color(.green.opacity(0.3)))
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(selectionGesture(scale: scale))
                if copied != nil {
                    Text("COPIED ✓")
                        .font(.callout.weight(.medium))
                        .padding(8)
                        .background(.regularMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding()
                        .allowsHitTesting(false)
                }
            }
            .task(id: copied?.id) {
                guard copied != nil else { return }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { copied = nil }
            }
        }
    }

    private func selectionGesture(scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard dragging || hypot(value.translation.width, value.translation.height) >= 3 else { return }
                dragging = true
                copied = nil
                document.current.select(
                    from: CGPoint(x: value.startLocation.x / scale, y: value.startLocation.y / scale),
                    to: CGPoint(x: value.location.x / scale, y: value.location.y / scale)
                )
            }
            .onEnded { value in
                defer { dragging = false }
                guard !dragging else { return }
                document.current.clearSelection()
                let point = CGPoint(x: value.startLocation.x / scale, y: value.startLocation.y / scale)
                guard let line = regions.first(where: { $0.boundingBox.contains(point) }) else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(line.text.replacingOccurrences(of: "\u{ad}", with: ""), forType: .string)
                copied = line
            }
    }

    private var textPanel: some View {
        VStack(spacing: 0) {
            Picker("Text Recognition", selection: $document.keepLines) {
                Text("Tidy Paragraphs").tag(false)
                Text("Original Lines").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            OCRTextEditor(draft: document.current)
                .id(document.keepLines)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ForEach(regions.filter(\.isQRCode)) { code in
                Divider()
                HStack {
                    Image(systemName: "qrcode").accessibilityLabel(Text("QR Code"))
                    Text(verbatim: code.text).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if code.isURL, let url = URL(string: code.text) {
                        Button("Open Link") { NSWorkspace.shared.open(url) }
                    }
                }
                .font(.callout)
                .padding(10)
            }
            Divider()
            HStack(spacing: 8) {
                if document.table != nil {
                    Button("Copy Table") { document.copyTable() }
                }
                Spacer(minLength: 0)
                Button("Translate") {
                    let draft = document.current
                    onTranslate(draft.selectedText ?? draft.textView.string)
                }
                Button("Copy All", action: onCopyAll)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .padding(12)
        }
        .background(.ultraThinMaterial)
    }
}

private struct OCRTextEditor: NSViewRepresentable {
    let draft: OCRDraft

    func makeNSView(context: Context) -> NSScrollView {
        DispatchQueue.main.async { [weak view = draft.textView] in
            view?.window?.makeFirstResponder(view)
        }
        return draft.scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
