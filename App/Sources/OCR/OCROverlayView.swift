// App/Sources/OCR/OCROverlayView.swift
import SwiftUI
import OCRKit

struct OCROverlayView: View {
    let image: CGImage
    let regions: [TextRegion]
    let totalChars: Int
    let onClose: () -> Void

    @State private var selectedID: UUID?
    @State private var copiedID: UUID?

    init(image: CGImage, regions: [TextRegion], onClose: @escaping () -> Void) {
        self.image = image
        self.regions = regions
        self.totalChars = regions.reduce(0) { $0 + $1.text.count }
        self.onClose = onClose
    }

    private var imageSize: CGSize {
        CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
    }

    var body: some View {
        HStack(spacing: 0) {
            imagePanel
                .frame(minWidth: 400)
            Divider()
            textPanel
                .frame(width: 300)
        }
        .frame(minWidth: 700, minHeight: 400)
    }

    // MARK: - Image Panel

    private var imagePanel: some View {
        GeometryReader { geo in
            let scale = min(
                (geo.size.width - 32) / imageSize.width,
                (geo.size.height - 32) / imageSize.height,
                1.0
            )
            let scaledW = imageSize.width * scale
            let scaledH = imageSize.height * scale

            ZStack {
                Color(white: 0.12)

                ZStack(alignment: .topLeading) {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .frame(width: scaledW, height: scaledH)

                    Canvas { ctx, _ in
                        let normalFill = Color.blue.opacity(0.1)
                        let normalStroke = Color.blue.opacity(0.4)
                        let activeFill = Color.green.opacity(0.15)
                        let activeStroke = Color.green.opacity(0.6)

                        for region in regions {
                            let isHighlighted = selectedID == region.id || copiedID == region.id
                            let rect = scaledRect(region.boundingBox, scale: scale)
                            let path = Path(roundedRect: rect, cornerRadius: 3)
                            ctx.fill(path, with: .color(isHighlighted ? activeFill : normalFill))
                            ctx.stroke(
                                path,
                                with: .color(isHighlighted ? activeStroke : normalStroke),
                                lineWidth: isHighlighted ? 2.0 : 1.5
                            )
                        }
                    }
                    .frame(width: scaledW, height: scaledH)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        if let hit = regions.last(where: { scaledRect($0.boundingBox, scale: scale).contains(location) }) {
                            selectAndCopy(hit)
                        }
                    }
                }
                .frame(width: scaledW, height: scaledH)
            }
        }
    }

    private func scaledRect(_ rect: CGRect, scale: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x * scale,
            y: rect.origin.y * scale,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    // MARK: - Text Panel

    private var textPanel: some View {
        VStack(spacing: 0) {
            let title = Text("Recognized Text").font(.system(size: 13, weight: .semibold))
            let counts = Text("\(regions.count) regions · \(totalChars) chars")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
            ViewThatFits(in: .horizontal) {
                HStack {
                    title
                    Spacer()
                    counts
                }
                VStack(alignment: .leading, spacing: 3) {
                    title
                    counts
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(regions) { region in
                        TextBlockView(
                            region: region,
                            isSelected: selectedID == region.id,
                            isCopied: copiedID == region.id
                        )
                        .onTapGesture { selectAndCopy(region) }
                    }
                }
                .padding(12)
            }

            Divider()

            HStack(spacing: 8) {
                Spacer()
                Button("Copy All") {
                    copyAll()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut("c", modifiers: .command)
            }
            .padding(12)
        }
        .background(.ultraThinMaterial)
    }

    // MARK: - Actions

    private func selectAndCopy(_ region: TextRegion) {
        selectedID = region.id
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(region.text, forType: .string)

        copiedID = region.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if copiedID == region.id {
                copiedID = nil
            }
        }
    }

    private func copyAll() {
        let allText = OCRContent.joinedText(regions, separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(allText, forType: .string)
        onClose()
    }
}

// MARK: - Text Block

private struct TextBlockView: View {
    let region: TextRegion
    let isSelected: Bool
    let isCopied: Bool

    var body: some View {
        HStack {
            if region.isQRCode {
                Text(verbatim: "QR")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor))
                    .accessibilityLabel(Text("QR Code"))
            }

            Text(region.text)
                .font(.system(size: 13))
                .lineLimit(nil)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isCopied {
                Text("COPIED ✓")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.green)
            }

            if region.isQRCode, region.isURL, let url = URL(string: region.text) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.borderless)
                .help("Open Link")
                .accessibilityLabel(Text("Open Link"))
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(backgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(borderColor, lineWidth: 1)
        )
        .contentShape(Rectangle())
    }

    private var backgroundColor: Color {
        if isCopied || isSelected { return Color.green.opacity(0.06) }
        return Color.white.opacity(0.04)
    }

    private var borderColor: Color {
        if isCopied || isSelected { return Color.green.opacity(0.25) }
        return Color.clear
    }
}
