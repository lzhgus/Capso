// App/Sources/OCR/OCROverlayView.swift
import SwiftUI
import OCRKit

struct OCROverlayView: View {
    let image: CGImage
    let regions: [TextRegion]
    let totalChars: Int
    let onClose: () -> Void
    private let regionIndex: OCRRegionSpatialIndex

    @State private var selectedID: UUID?
    @State private var copiedID: UUID?

    init(image: CGImage, regions: [TextRegion], onClose: @escaping () -> Void) {
        self.image = image
        self.regions = regions
        self.totalChars = regions.reduce(0) { $0 + $1.text.count }
        self.onClose = onClose
        self.regionIndex = OCRRegionSpatialIndex(
            regions: regions,
            imageSize: CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        )
    }

    private var imageSize: CGSize {
        CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
    }

    private var highlightedRegions: [TextRegion] {
        guard selectedID != nil || copiedID != nil else { return [] }
        return regionIndex.regions(matching: selectedID, or: copiedID)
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

                    OCRStaticRegionsCanvas(regions: regions, scale: scale)
                        .equatable()
                        .frame(width: scaledW, height: scaledH)
                        .allowsHitTesting(false)

                    OCRHighlightedRegionsCanvas(
                        highlightedRegions: highlightedRegions,
                        scale: scale
                    )
                    .frame(width: scaledW, height: scaledH)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        guard scale > 0 else { return }
                        let imagePoint = CGPoint(x: location.x / scale, y: location.y / scale)
                        if let hit = regionIndex.hitTest(atImagePoint: imagePoint) {
                            selectAndCopy(hit)
                        }
                    }
                }
                .frame(width: scaledW, height: scaledH)
            }
        }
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

// MARK: - Split Static / Active Region Canvases & Spatial Hit-Test Index

/// Renders all static unselected OCR region boxes into a single batched Path.
/// Isolated from `selectedID` / `copiedID` so clicking a region never redraws all N boxes.
private struct OCRStaticRegionsCanvas: View, Equatable {
    let regions: [TextRegion]
    let scale: CGFloat

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scale == rhs.scale && lhs.regions.count == rhs.regions.count
            && lhs.regions.first?.id == rhs.regions.first?.id
            && lhs.regions.last?.id == rhs.regions.last?.id
    }

    var body: some View {
        Canvas { ctx, _ in
            guard !regions.isEmpty else { return }
            var normalPath = Path()
            for region in regions {
                let box = region.boundingBox
                let rect = CGRect(
                    x: box.origin.x * scale,
                    y: box.origin.y * scale,
                    width: box.width * scale,
                    height: box.height * scale
                )
                normalPath.addRoundedRect(in: rect, cornerSize: CGSize(width: 3, height: 3))
            }
            ctx.fill(normalPath, with: .color(Color.blue.opacity(0.1)))
            ctx.stroke(normalPath, with: .color(Color.blue.opacity(0.4)), lineWidth: 1.5)
        }
    }
}

/// Renders only the 0–2 active (selected / recently copied) region highlights on top.
private struct OCRHighlightedRegionsCanvas: View {
    let highlightedRegions: [TextRegion]
    let scale: CGFloat

    var body: some View {
        Canvas { ctx, _ in
            guard !highlightedRegions.isEmpty else { return }
            var activePath = Path()
            for region in highlightedRegions {
                let box = region.boundingBox
                let rect = CGRect(
                    x: box.origin.x * scale,
                    y: box.origin.y * scale,
                    width: box.width * scale,
                    height: box.height * scale
                )
                activePath.addRoundedRect(in: rect, cornerSize: CGSize(width: 3, height: 3))
            }
            ctx.fill(activePath, with: .color(Color.green.opacity(0.15)))
            ctx.stroke(activePath, with: .color(Color.green.opacity(0.6)), lineWidth: 2.0)
        }
    }
}

/// Flat CSR 16×16 spatial grid for O(1) OCR region tap hit testing (matching `.last(where:)` order).
private struct OCRRegionSpatialIndex {
    private static let gridCols = 16
    private static let gridRows = 16

    private let regions: [TextRegion]
    private let boxes: [CGRect]
    private let indexByID: [UUID: Int]
    private let width: CGFloat
    private let height: CGFloat
    private let invCellWidth: CGFloat
    private let invCellHeight: CGFloat
    private let cellOffsets: [Int32]
    private let cellEntries: [Int32]
    private let hasGrid: Bool

    init(regions: [TextRegion], imageSize: CGSize) {
        self.regions = regions
        var flatBoxes: [CGRect] = []
        flatBoxes.reserveCapacity(regions.count)
        var byID: [UUID: Int] = [:]
        byID.reserveCapacity(regions.count)
        for (i, region) in regions.enumerated() {
            flatBoxes.append(region.boundingBox)
            byID[region.id] = i
        }
        self.boxes = flatBoxes
        self.indexByID = byID
        guard imageSize.width > 0, imageSize.height > 0, !regions.isEmpty else {
            self.width = 0
            self.height = 0
            self.invCellWidth = 0
            self.invCellHeight = 0
            self.cellOffsets = []
            self.cellEntries = []
            self.hasGrid = false
            return
        }

        let bounds = CGRect(origin: .zero, size: imageSize)
        let cols = Self.gridCols
        let rows = Self.gridRows
        let cellCount = cols * rows
        let invW = CGFloat(cols) / bounds.width
        let invH = CGFloat(rows) / bounds.height

        var counts = Array(repeating: Int32(0), count: cellCount)
        var ranges: [(index: Int32, minCol: Int, maxCol: Int, minRow: Int, maxRow: Int)] = []
        ranges.reserveCapacity(regions.count)
        for (index, box) in flatBoxes.enumerated() {
            let clipped = box.intersection(bounds)
            guard !clipped.isNull, !clipped.isEmpty else { continue }
            let minCol = max(0, min(cols - 1, Int(clipped.minX * invW)))
            let maxCol = max(0, min(cols - 1, Int(clipped.maxX * invW)))
            let minRow = max(0, min(rows - 1, Int(clipped.minY * invH)))
            let maxRow = max(0, min(rows - 1, Int(clipped.maxY * invH)))
            ranges.append((Int32(index), minCol, maxCol, minRow, maxRow))
            for row in minRow...maxRow {
                let rowOffset = row * cols
                for col in minCol...maxCol {
                    counts[rowOffset + col] &+= 1
                }
            }
        }

        var offsets = Array(repeating: Int32(0), count: cellCount + 1)
        var total: Int32 = 0
        for i in 0..<cellCount {
            offsets[i] = total
            total &+= counts[i]
        }
        offsets[cellCount] = total

        var entries = Array(repeating: Int32(0), count: Int(total))
        var cursor = offsets
        for item in ranges {
            for row in item.minRow...item.maxRow {
                let rowOffset = row * cols
                for col in item.minCol...item.maxCol {
                    let cell = rowOffset + col
                    let pos = Int(cursor[cell])
                    entries[pos] = item.index
                    cursor[cell] &+= 1
                }
            }
        }

        self.width = imageSize.width
        self.height = imageSize.height
        self.invCellWidth = invW
        self.invCellHeight = invH
        self.cellOffsets = offsets
        self.cellEntries = entries
        self.hasGrid = true
    }

    func regions(matching firstID: UUID?, or secondID: UUID?) -> [TextRegion] {
        var result: [TextRegion] = []
        if let firstID, let idx = indexByID[firstID] {
            result.append(regions[idx])
        }
        if let secondID, secondID != firstID, let idx = indexByID[secondID] {
            result.append(regions[idx])
        }
        return result
    }

    func hitTest(atImagePoint point: CGPoint) -> TextRegion? {
        if hasGrid && point.x >= 0 && point.x < width && point.y >= 0 && point.y < height {
            let col = min(Self.gridCols - 1, Int(point.x * invCellWidth))
            let row = min(Self.gridRows - 1, Int(point.y * invCellHeight))
            let cell = row * Self.gridCols + col
            let start = Int(cellOffsets[cell])
            var i = Int(cellOffsets[cell + 1]) - 1
            while i >= start {
                let idx = Int(cellEntries[i])
                if boxes[idx].contains(point) {
                    return regions[idx]
                }
                i -= 1
            }
            return nil
        }
        for i in stride(from: boxes.count - 1, through: 0, by: -1) {
            if boxes[i].contains(point) {
                return regions[i]
            }
        }
        return nil
    }
}
