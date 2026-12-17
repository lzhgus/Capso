import CoreGraphics
import Foundation

/// The first frame stays intact. Each subsequent capture contributes only its
/// selected horizontal band, in top-left image coordinates.
public struct SubtitleStack: Sendable {
    public struct Strip: Identifiable, Sendable {
        public let id = UUID()
        public let image: CGImage
    }

    public enum Failure: Error {
        case invalidFrame
        case limitReached
        case renderingFailed
    }

    public let firstFrame: CGImage
    /// Re-exporting the same composition keeps its identity until an edit.
    public private(set) var revisionID = UUID()
    public private(set) var strips: [Strip] = [] {
        didSet { revisionID = UUID() }
    }
    public private(set) var height: Int

    public init(firstFrame: CGImage) {
        self.firstFrame = firstFrame
        self.height = firstFrame.height
    }

    public func crop(frame: CGImage, rows: Range<Int>) throws -> CGImage {
        guard frame.width == firstFrame.width, frame.height == firstFrame.height,
              !rows.isEmpty, rows.lowerBound >= 0, rows.upperBound <= frame.height,
              let crop = frame.cropping(to: CGRect(x: 0, y: rows.lowerBound, width: frame.width, height: rows.count))
        else { throw Failure.invalidFrame }
        return crop
    }

    public mutating func append(frame: CGImage, rows: Range<Int>) throws {
        let crop = try crop(frame: frame, rows: rows)
        try appendCropped(crop)
    }

    mutating func appendCropped(_ crop: CGImage) throws {
        // Match the scroll capture height cap and bound the RGBA canvas on wide displays.
        guard height + crop.height <= min(30_000, 64_000_000 / firstFrame.width) else {
            throw Failure.limitReached
        }

        // A CGImage crop retains the whole source buffer. Store a compact copy.
        let context = try makeContext(height: crop.height)
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        guard let strip = context.makeImage() else { throw Failure.renderingFailed }
        strips.append(Strip(image: strip))
        height += strip.height
    }

    public mutating func move(id: UUID, by offset: Int) {
        guard let index = strips.firstIndex(where: { $0.id == id }),
              offset >= -index, offset < strips.count - index else { return }
        strips.insert(strips.remove(at: index), at: index + offset)
    }

    public mutating func remove(id: UUID) {
        var removedHeight = 0
        strips.removeAll { strip in
            guard strip.id == id else { return false }
            removedHeight += strip.image.height
            return true
        }
        height -= removedHeight
    }

    public func render() throws -> CGImage {
        guard !strips.isEmpty else { return firstFrame }
        let total = height
        let context = try makeContext(height: total)
        var y = total - firstFrame.height
        context.draw(firstFrame, in: CGRect(x: 0, y: y, width: firstFrame.width, height: firstFrame.height))
        for strip in strips {
            let image = strip.image
            y -= image.height
            context.draw(image, in: CGRect(x: 0, y: y, width: image.width, height: image.height))
        }
        guard let result = context.makeImage() else { throw Failure.renderingFailed }
        return result
    }

    private func makeContext(height: Int) throws -> CGContext {
        let space = firstFrame.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        guard let context = CGContext(
            data: nil, width: firstFrame.width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw Failure.renderingFailed }
        return context
    }
}
