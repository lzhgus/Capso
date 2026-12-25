import CoreGraphics
import Foundation
import Vision

/// A recognized line and the part of the image it was read from.
struct RecognizedLine {
    let observation: VNRecognizedTextObservation
    let tile: CGRect

    var box: CGRect { pixelRect(observation.boundingBox) }

    /// The box of a slanted line is taller than its text.
    var textHeight: CGFloat {
        let top = observation.topLeft, bottom = observation.bottomLeft
        return hypot((top.x - bottom.x) * tile.width, (top.y - bottom.y) * tile.height)
    }

    /// Converts a box Vision reported for this line to top-left image coordinates.
    func pixelRect(_ box: CGRect) -> CGRect {
        TextRecognizer.pixelRect(fromVision: box, imageSize: tile.size)
            .offsetBy(dx: tile.minX, dy: tile.minY)
    }
}

/// Vision shrinks an image to a fixed size to look for text, so when the text is small
/// for the image it is misread or missed, sometimes all of it. Such images are read
/// again in tiles.
enum TiledTextRequest {
    /// 13 px text is still found in an image this size, but not in one of 1400 px.
    private static let minimumTileSize = 1200
    /// Larger images may hold smaller text than the lines found so far.
    private static let maximumTileSize = 2000
    /// The image size, in heights of its smallest line, up to which text is read reliably.
    private static let readableLineHeights: CGFloat = 60
    /// Taller than a line of text, so a line cut by one tile is whole in the next.
    private static let overlap = 100

    static func perform(on image: CGImage, configure: (VNRecognizeTextRequest) -> Void) throws -> [RecognizedLine] {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let wholeImageLines = try read(image, tile: bounds, configure: configure)
        let smallestLine = wholeImageLines.map(\.box.height).min() ?? 0
        let tileSize = min(max(minimumTileSize, Int(smallestLine * readableLineHeights)), maximumTileSize)
        guard max(image.width, image.height) > tileSize else { return wholeImageLines }

        // Tiles would cut these.
        var lines = wholeImageLines.filter { $0.box.width > CGFloat(tileSize) * 2 / 3 }
        var y = 0
        while true {
            var nextY = y + tileSize - overlap
            var x = 0
            while true {
                var nextX = x + tileSize - overlap
                let tile = CGRect(x: x, y: y, width: tileSize, height: tileSize).intersection(bounds)
                if let unread = painting(over: lines.map(\.box), in: image, tile: tile) {
                    for line in try read(unread, tile: tile, configure: configure) {
                        let box = line.box
                        // A line cut between two words ends a space before the edge.
                        let isCutAtRight = tile.maxX < bounds.maxX && box.maxX > tile.maxX - line.textHeight
                        let isCutAtBottom = tile.maxY < bounds.maxY && box.maxY > tile.maxY - 3
                        // Start the next tile at a line this one cuts, unless that hardly moves it.
                        if isCutAtRight, box.minX > tile.minX + tile.width / 3 {
                            nextX = min(nextX, Int(box.minX) - 4)
                        } else if isCutAtBottom, box.minY > tile.minY + tile.height / 3 {
                            nextY = min(nextY, Int(box.minY) - 4)
                        } else {
                            lines.append(line)
                        }
                    }
                }
                if tile.maxX == bounds.maxX { break }
                x = nextX
            }
            if y + tileSize >= image.height { break }
            y = nextY
        }
        return lines
    }

    private static func read(
        _ image: CGImage, tile: CGRect, configure: (VNRecognizeTextRequest) -> Void
    ) throws -> [RecognizedLine] {
        // Vision can report a failure here without `perform` throwing.
        var failure: Error?
        let request = VNRecognizeTextRequest { failure = $1 }
        configure(request)
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        if let failure { throw failure }
        return (request.results ?? []).map { RecognizedLine(observation: $0, tile: tile) }
    }

    /// The tile with `boxes` filled in, or nil when nothing else is in it.
    private static func painting(over boxes: [CGRect], in image: CGImage, tile: CGRect) -> CGImage? {
        let width = Int(tile.width), height = Int(tile.height)
        guard let crop = image.cropping(to: tile),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = context.data else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))

        let pixels = data.bindMemory(to: UInt32.self, capacity: width * height)
        for box in boxes {
            let area = box.insetBy(dx: -2, dy: -2).integral.intersection(tile)
            guard !area.isEmpty else { continue }
            let left = Int(area.minX - tile.minX), top = Int(area.minY - tile.minY)
            let background = pixels[top * width + left]
            for row in top..<(top + Int(area.height)) {
                (pixels + row * width + left).update(repeating: background, count: Int(area.width))
            }
        }
        let isBlank = memcmp(pixels, pixels + 1, (width * height - 1) * 4) == 0
        return isBlank ? nil : context.makeImage()
    }
}
