import AVFoundation
import CoreImage
import EffectsKit
import Foundation
import ImageIO
import SharedKit
import Testing

@testable import EditorKit
@testable import ExportKit

@Suite("Cursor shape export", .serialized)
struct CursorShapeExportTests {
    private static let size = CGSize(width: 320, height: 240)

    private func temporaryURL(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-cursor-export-\(UUID().uuidString).\(ext)")
    }

    /// Exports a white video with a cursor in the middle: an arrow, then an I-beam from 1 s on.
    private func export(
        _ source: URL, as format: ExportFormat, scale: Double, sprites: CursorSpriteBank? = nil
    ) async throws -> URL {
        let project = RecordingProject(
            sourceVideoURL: source, cursorScale: scale, videoDuration: 2,
            videoSize: Self.size, recordingAreaSize: Self.size, backgroundStyle: BackgroundStyle(enabled: false)
        )
        let timeline = SmoothedCursorTimeline(xs: [0.5, 0.5], ys: [0.5, 0.5], sampleInterval: 2, duration: 2)
        let provider = CursorOverlayProvider(events: [
            CursorEvent(timestamp: 0, x: 0.5, y: 0.5, type: .move, shape: .arrow),
            CursorEvent(timestamp: 1, x: 0.5, y: 0.5, type: .move, shape: .iBeam),
        ])
        let destination = temporaryURL(format.rawValue)
        switch format {
        case .mp4:
            return try await CompositorExporter.export(
                source: source, project: project, cursorTimeline: timeline, zoomInterpolator: nil,
                cursorSprites: sprites, cursorOverlayProvider: provider, destination: destination, quality: .maximum
            )
        case .gif:
            return try await CompositorExporter.exportGIF(
                source: source, project: project, cursorTimeline: timeline, zoomInterpolator: nil,
                cursorSprites: sprites, cursorOverlayProvider: provider, destination: destination, quality: .maximum
            )
        case .m4a:
            preconditionFailure("Expected video format")
        }
    }

    private func image(in url: URL, at time: Double) async throws -> CGImage {
        if url.pathExtension == "gif" {
            let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            var end = 0.0
            for index in 0..<CGImageSourceGetCount(gif) {
                let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
                let info = try #require(properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any])
                end += info[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0
                if end > time { return try #require(CGImageSourceCreateImageAtIndex(gif, index, nil)) }
            }
            throw CocoaError(.fileReadCorruptFile)
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    /// Dark pixels relative to the cursor's position, y pointing down.
    private func darkPixels(in url: URL, at time: Double) async throws -> [(x: Int, y: Int)] {
        let image = try await image(in: url, at: time)
        let (width, height) = (image.width, image.height)
        #expect(CGSize(width: width, height: height) == Self.size)
        var bytes = [UInt8](repeating: 0, count: width * height)
        let context = try #require(CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes.indices.filter { bytes[$0] < 110 }.map { ($0 % width - width / 2, $0 / width - height / 2) }
    }

    @Test("The exported cursor changes shape and follows the size setting", arguments: [ExportFormat.mp4, .gif])
    func shapeAndSize(format: ExportFormat) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240
        ) { _ in (1, 1, 1) }
        defer { try? FileManager.default.removeItem(at: source) }

        var areas: [Double: [Int]] = [:]
        for scale in [1.0, 2.0] {
            let result = try await export(source, as: format, scale: scale)
            defer { try? FileManager.default.removeItem(at: result) }
            let arrow = try await darkPixels(in: result, at: 0.5)
            let iBeam = try await darkPixels(in: result, at: 1.5)
            try #require(!arrow.isEmpty && !iBeam.isEmpty)
            // The arrow hangs down and right from its tip; the I-beam is centred.
            #expect(arrow.allSatisfy { $0.x >= -2 && $0.y >= -2 })
            #expect(abs(iBeam.map(\.y).min()! + iBeam.map(\.y).max()!) <= 3)
            #expect(abs(iBeam.map(\.x).min()! + iBeam.map(\.x).max()!) <= 3)
            #expect(iBeam.contains { $0.y < -4 })
            areas[scale] = [arrow.count, iBeam.count]
        }
        let (small, large) = (try #require(areas[1]), try #require(areas[2]))
        #expect(large[0] > small[0] * 2 && large[1] > small[1] * 2, "\(areas)")
    }

    @Test("Given sprites are used instead of ones made from the project")
    func givenSprites() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240
        ) { _ in (1, 1, 1) }
        defer { try? FileManager.default.removeItem(at: source) }
        let result = try await export(
            source, as: .mp4, scale: 1, sprites: VectorCursorRenderer.makeBank(targetHeight: 96)
        )
        defer { try? FileManager.default.removeItem(at: result) }
        #expect(try await darkPixels(in: result, at: 0.5).map(\.y).max()! > 60)
    }
}
