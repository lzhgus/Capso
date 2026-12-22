import AVFoundation
import Foundation
import ImageIO
import SharedKit
import Testing

@testable import EditorKit
@testable import ExportKit

@Suite("Caption export", .serialized)
struct CaptionExportTests {
    private static let size = CGSize(width: 320, height: 240)
    private static let style = CaptionStyle(size: .large, appearance: .light)

    private func makeSource(duration: Double = 3, frameTimes: [Double]? = nil) async throws -> URL {
        try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: duration, width: 320, height: 240, frameTimes: frameTimes
        ) { _ in (0, 0, 0) }
    }

    private func cue(_ start: Double, _ end: Double, _ text: String = "Hello") -> CaptionCue {
        CaptionCue(startTime: start, endTime: end, text: text)
    }

    private func export(
        _ source: URL, as format: ExportFormat, captions: [CaptionCue], style: CaptionStyle = style,
        duration: Double = 3, trims: [TrimRegion] = [], speeds: [RecordingEffectSegment] = []
    ) async throws -> (url: URL, project: RecordingProject) {
        var project = RecordingProject(
            sourceVideoURL: source, showsCursor: false, videoDuration: duration, videoSize: Self.size,
            recordingAreaSize: Self.size, trimRegions: trims, backgroundStyle: BackgroundStyle(enabled: false),
            captions: captions, captionStyle: style
        )
        project.effectSegments = speeds
        let timeline = CaptionTimeline(cues: captions)
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-caption-export-\(UUID().uuidString).\(format.rawValue)")
        switch format {
        case .mp4:
            return (try await CompositorExporter.export(
                source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                captionTimeline: timeline, captionStyle: style, destination: destination, quality: .maximum
            ), project)
        case .gif:
            return (try await CompositorExporter.exportGIF(
                source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                captionTimeline: timeline, captionStyle: style, destination: destination, quality: .maximum
            ), project)
        case .m4a:
            preconditionFailure("Expected video format")
        }
    }

    private func delay(of index: Int, in gif: CGImageSource) throws -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
        let info = try #require(properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any])
        return info[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0
    }

    private func image(in url: URL, at time: Double) async throws -> CGImage {
        if url.pathExtension == "gif" {
            let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            var index = 0
            var end = try delay(of: 0, in: gif)
            while end <= time, index + 1 < CGImageSourceGetCount(gif) {
                index += 1
                end += try delay(of: index, in: gif)
            }
            return try #require(CGImageSourceCreateImageAtIndex(gif, index, nil))
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    /// Width of the bright panel along a row just above its lower edge, below the text; 0 without
    /// a caption, as the recording itself is black.
    private func panelWidth(in url: URL, at time: Double) async throws -> Int {
        let image = try await image(in: url, at: time)
        let (width, height) = (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let origin = CaptionOverlayRenderer.badgeOrigin(
            badgeSize: CGSize(width: 10, height: 10), canvasSize: Self.size, position: .bottom
        )
        let row = height - 1 - Int(origin.y + 4)
        return (0..<width).filter { bytes[(row * width + $0) * 4 + 1] > 150 }.count
    }

    private func expect(
        _ url: URL, _ expected: [(time: Double, text: String?)], sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        for (time, text) in expected {
            let width = try await panelWidth(in: url, at: time)
            var panel: CGFloat = 0
            if let text {
                panel = try #require(CaptionOverlayRenderer().badge(
                    text: text, style: Self.style, canvasSize: Self.size
                )).size.width
            }
            // The row is slightly shorter at the rounded corners.
            #expect(abs(CGFloat(width) - panel) < 14, "\(time) \(text ?? "-") \(width)", sourceLocation: sourceLocation)
        }
    }

    @Test("Captions are burned in while they're active, unless switched off", arguments: [ExportFormat.mp4, .gif])
    func visibility(format: ExportFormat) async throws {
        let source = try await makeSource()
        defer { try? FileManager.default.removeItem(at: source) }
        var disabled = Self.style
        disabled.enabled = false
        let shown = try await export(source, as: format, captions: [cue(1, 2)]).url
        let hidden = try await export(source, as: format, captions: [cue(1, 2)], style: disabled).url
        defer { [shown, hidden].forEach { try? FileManager.default.removeItem(at: $0) } }
        try await expect(shown, [(0.8, nil), (1.2, "Hello"), (1.8, "Hello"), (2.2, nil)])
        try await expect(hidden, [(1.5, nil)])
    }

    @Test("Captions change while the recorded screen is still", arguments: [ExportFormat.mp4, .gif])
    func stillScreen(format: ExportFormat) async throws {
        let source = try await makeSource(duration: 4, frameTimes: [0, 0.1, 3.8])
        defer { try? FileManager.default.removeItem(at: source) }
        let result = try await export(
            source, as: format, captions: [cue(1, 2, "Hi"), cue(2, 3, "A longer caption")], duration: 4
        ).url
        defer { try? FileManager.default.removeItem(at: result) }
        try await expect(result, [(0.8, nil), (1.5, "Hi"), (1.8, "Hi"), (2.2, "A longer caption"), (3.2, nil)])
    }

    @Test("Burned-in captions and the exported file agree after cuts and speed changes", arguments: [ExportFormat.mp4, .gif])
    func editedTimeline(format: ExportFormat) async throws {
        let source = try await makeSource(duration: 5)
        defer { try? FileManager.default.removeItem(at: source) }
        // One second is cut out, then 3–5 s play at double speed.
        let (url, project) = try await export(
            source, as: format,
            captions: [cue(0.6, 2.4, "Hi"), cue(1.2, 1.8, "Never shown"), cue(3.4, 4.4, "A longer caption")],
            duration: 5, trims: [TrimRegion(startTime: 1, endTime: 2)],
            speeds: [RecordingEffectSegment(startTime: 3, endTime: 5, payload: .speed(SpeedEffectPayload(rate: 2)))]
        )
        defer { try? FileManager.default.removeItem(at: url) }
        try await expect(url, [
            (0.4, nil), (0.8, "Hi"), (1.2, "Hi"), (1.6, nil), (2.05, nil), (2.35, "A longer caption"),
            (2.55, "A longer caption"), (2.85, nil),
        ])

        let file = SubtitleFileCodec.remapForExport(project.captions, speedMap: project.speedMap)
        #expect(file.map(\.text) == ["Hi", "A longer caption"])
        for (cue, times) in zip(file, [(0.6, 1.4), (2.2, 2.7)]) {
            #expect(abs(cue.startTime - times.0) < 0.001 && abs(cue.endTime - times.1) < 0.001, "\(cue)")
        }
    }
}
