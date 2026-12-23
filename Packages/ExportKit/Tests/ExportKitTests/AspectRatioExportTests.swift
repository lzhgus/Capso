import AVFoundation
import Foundation
import ImageIO
import SharedKit
import Testing

@testable import EditorKit
@testable import ExportKit

@Suite("Aspect ratio export", .serialized)
struct AspectRatioExportTests {
    private static let ratios: [VideoAspectRatio] = [.vertical9x16, .square1x1, .widescreen16x9]

    private func style(_ ratio: VideoAspectRatio) -> BackgroundStyle {
        BackgroundStyle(
            enabled: true, solidColor: .white, padding: 20, cornerRadius: 0, shadowEnabled: false, aspectRatio: ratio
        )
    }

    private func export(
        _ ratio: VideoAspectRatio, size: CGSize, as format: ExportFormat,
        quality: ExportQuality = .maximum, codec: VideoCodec = .h264, duration: Double = 0.5
    ) async throws -> CGImage {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: duration, width: Int(size.width), height: Int(size.height)
        ) { _ in (1, 0, 0) }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-ratio-\(UUID().uuidString).\(format.rawValue)")
        defer { [source, destination].forEach { try? FileManager.default.removeItem(at: $0) } }
        let project = RecordingProject(
            sourceVideoURL: source, showsCursor: false, videoDuration: duration,
            videoSize: size, recordingAreaSize: size, backgroundStyle: style(ratio)
        )
        switch format {
        case .mp4:
            _ = try await CompositorExporter.export(
                source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                destination: destination, quality: quality, codec: codec
            )
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: destination))
            return try await generator.image(at: .zero).image
        case .gif:
            _ = try await CompositorExporter.exportGIF(
                source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                destination: destination, quality: quality
            )
            // Images are decoded lazily, after the file is gone.
            let gif = try #require(CGImageSourceCreateWithData(try Data(contentsOf: destination) as CFData, nil))
            return try #require(CGImageSourceCreateImageAtIndex(gif, 0, nil))
        case .m4a:
            preconditionFailure("Expected video format")
        }
    }

    /// Checks that the red recording lies whole where the layout puts it, with only white around it.
    private func expectLayout(of image: CGImage, _ ratio: VideoAspectRatio, source: CGSize) throws {
        let (width, height) = (image.width, image.height)
        #expect(width % 2 == 0 && height % 2 == 0, "\(width)x\(height)")
        let target = try #require(ratio.ratio)
        let error = min(
            abs(CGFloat(width) - CGFloat(height) * target), abs(CGFloat(height) - CGFloat(width) / target)
        )
        #expect(error <= 2, "\(width)x\(height)")

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        func pixel(_ x: Int, _ row: Int) -> (r: UInt8, g: UInt8) {
            let i = (row * width + x) * 4
            return (bytes[i], bytes[i + 1])
        }

        let layout = FrameCompositor.canvasLayout(sourceSize: source, backgroundStyle: style(ratio), outputScale: 1)
        let scale = CGFloat(width) / layout.canvasSize.width
        let columns = (0..<width).filter { pixel($0, height / 2).g < 128 }
        let rows = (0..<height).filter { pixel(width / 2, $0).g < 128 }
        let left = try #require(columns.first), right = try #require(columns.last)
        let top = try #require(rows.first), bottom = try #require(rows.last)
        #expect(abs(CGFloat(left) - layout.frameRect.minX * scale) <= 2)
        #expect(abs(CGFloat(right + 1) - layout.frameRect.maxX * scale) <= 2)
        #expect(abs(CGFloat(height - top) - layout.frameRect.maxY * scale) <= 2)
        #expect(abs(CGFloat(height - bottom - 1) - layout.frameRect.minY * scale) <= 2)

        // Nothing is dark: red and white both have a full red channel. Right along the recording's
        // edge, chroma subsampling blends the two into darker pixels.
        func isNearEdge(_ x: Int, _ row: Int) -> Bool {
            [left, right].contains { abs(x - $0) <= 3 } || [top, bottom].contains { abs(row - $0) <= 3 }
        }
        var darkPixels = 0
        for row in 0..<height { for x in 0..<width where pixel(x, row).r <= 190 && !isNearEdge(x, row) { darkPixels += 1 } }
        #expect(darkPixels == 0)
        for (x, row) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)] {
            #expect(pixel(x, row).g > 230)
        }
    }

    @Test("A landscape recording is exported whole in the chosen ratio", arguments: ratios, [ExportFormat.mp4, .gif])
    func landscape(ratio: VideoAspectRatio, format: ExportFormat) async throws {
        let size = CGSize(width: 640, height: 400)
        try expectLayout(of: try await export(ratio, size: size, as: format), ratio, source: size)
    }

    @Test("Scaled-down exports keep the ratio", arguments: ratios, [ExportFormat.mp4, .gif])
    func scaledDown(ratio: VideoAspectRatio, format: ExportFormat) async throws {
        let size = CGSize(width: 1600, height: 1000)
        let image = try await export(ratio, size: size, as: format, quality: .web, duration: 0.2)
        try expectLayout(of: image, ratio, source: size)
    }

    @Test("A Retina recording exports to a tall canvas", arguments: [VideoCodec.h264, .hevc])
    func retinaVertical(codec: VideoCodec) async throws {
        let size = CGSize(width: 2880, height: 1800)
        let image = try await export(.vertical9x16, size: size, as: .mp4, codec: codec, duration: 0.2)
        #expect(CGSize(width: image.width, height: image.height) == CGSize(width: 2920, height: 5192))
        try expectLayout(of: image, .vertical9x16, source: size)
    }

    @Test("A 5K recording in 9:16 encodes at maximum quality", arguments: VideoCodec.allCases)
    func fiveKVertical(codec: VideoCodec) async throws {
        let image = try await export(
            .vertical9x16, size: CGSize(width: 5120, height: 2880), as: .mp4, codec: codec, duration: 0.1
        )
        #expect(image.width * image.height <= 35_000_000 && image.width * image.height > 34_000_000)
        let aspect = Double(image.width) / Double(image.height)
        let targetAspect = 9.0 / 16.0
        #expect(abs(aspect - targetAspect) < 0.001)
    }
}
