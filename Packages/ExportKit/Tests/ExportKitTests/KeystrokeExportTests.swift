import AVFoundation
import EffectsKit
import Foundation
import ImageIO
import SharedKit
import Testing

@testable import EditorKit
@testable import ExportKit

@Suite("Keystroke export", .serialized)
struct KeystrokeExportTests {
    private static let size = CGSize(width: 320, height: 240)
    private static let overlay = KeystrokeOverlayStyle(size: .large, appearance: .light)

    private func makeSource(duration: Double = 3, frameTimes: [Double]? = nil) async throws -> URL {
        try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: duration, width: 320, height: 240, frameTimes: frameTimes
        ) { _ in (0, 0, 0) }
    }

    private func key(_ time: Double, _ label: String, command: Bool = false) -> KeystrokeEvent {
        KeystrokeEvent(timestamp: time, label: label, isCommand: command)
    }

    private func export(
        _ source: URL, as format: ExportFormat, keys: [KeystrokeEvent], overlay: KeystrokeOverlayStyle = overlay,
        duration: Double = 3, trims: [TrimRegion] = [], speeds: [RecordingEffectSegment] = []
    ) async throws -> URL {
        var project = RecordingProject(
            sourceVideoURL: source, showsCursor: false, videoDuration: duration, videoSize: Self.size,
            recordingAreaSize: Self.size, trimRegions: trims, backgroundStyle: BackgroundStyle(enabled: false),
            keystrokeOverlay: overlay
        )
        project.effectSegments = speeds
        let timeline = KeystrokeTimeline(events: keys)
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-keystroke-export-\(UUID().uuidString).\(format.rawValue)")
        switch format {
        case .mp4:
            return try await CompositorExporter.export(
                source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                keystrokeTimeline: timeline, keystrokeOverlay: overlay, destination: destination, quality: .maximum
            )
        case .gif:
            return try await CompositorExporter.exportGIF(
                source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                keystrokeTimeline: timeline, keystrokeOverlay: overlay, destination: destination, quality: .maximum
            )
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

    /// Brightness just inside the left edge of the badge for `text`; the recording itself is black.
    private func brightness(in url: URL, at time: Double, text: String) async throws -> Int {
        let badge = try #require(KeystrokeOverlayRenderer().badge(
            text: text, style: Self.overlay, canvasSize: Self.size
        ))
        let origin = KeystrokeOverlayRenderer.badgeOrigin(
            badgeSize: badge.size, canvasSize: Self.size, position: .bottomCenter
        )
        let image = try await image(in: url, at: time)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(
            x: -(origin.x + 5).rounded(), y: -(origin.y + badge.size.height / 2).rounded(),
            width: CGFloat(image.width), height: CGFloat(image.height)
        ))
        return Int(pixel[1])
    }

    private func expect(
        _ url: URL, _ expected: [(time: Double, text: String, isVisible: Bool)],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        for (time, text, isVisible) in expected {
            let value = try await brightness(in: url, at: time, text: text)
            #expect(isVisible ? value > 180 : value < 40, "\(time) \(text) \(value)", sourceLocation: sourceLocation)
        }
    }

    @Test("Keystrokes appear while they're active, unless switched off", arguments: [ExportFormat.mp4, .gif])
    func visibility(format: ExportFormat) async throws {
        let source = try await makeSource()
        defer { try? FileManager.default.removeItem(at: source) }
        let keys = [key(1, "⌘S", command: true)]

        let shown = try await export(source, as: format, keys: keys)
        var disabled = Self.overlay
        disabled.enabled = false
        let hidden = try await export(source, as: format, keys: keys, overlay: disabled)
        defer { [shown, hidden].forEach { try? FileManager.default.removeItem(at: $0) } }

        try await expect(shown, [(0.8, "⌘S", false), (1.5, "⌘S", true), (2.2, "⌘S", true), (2.9, "⌘S", false)])
        try await expect(hidden, [(1.5, "⌘S", false)])
    }

    @Test("Showing only shortcuts leaves typing out", arguments: [ExportFormat.mp4, .gif])
    func shortcutsOnly(format: ExportFormat) async throws {
        let source = try await makeSource()
        defer { try? FileManager.default.removeItem(at: source) }
        let keys = [key(0.2, "a"), key(1.8, "⌘S", command: true)]
        var shortcuts = Self.overlay
        shortcuts.shortcutsOnly = true

        let all = try await export(source, as: format, keys: keys)
        let filtered = try await export(source, as: format, keys: keys, overlay: shortcuts)
        defer { [all, filtered].forEach { try? FileManager.default.removeItem(at: $0) } }
        try await expect(all, [(0.8, "a", true), (2.3, "⌘S", true)])
        try await expect(filtered, [(0.8, "a", false), (2.3, "⌘S", true)])
    }

    @Test("Keystrokes stay in sync across a cut", arguments: [ExportFormat.mp4, .gif])
    func cut(format: ExportFormat) async throws {
        let source = try await makeSource()
        defer { try? FileManager.default.removeItem(at: source) }
        // Pressed at 2 s, so at 1 s once the second before it is gone.
        let result = try await export(
            source, as: format, keys: [key(2, "⌘S", command: true)], trims: [TrimRegion(startTime: 0.5, endTime: 1.5)]
        )
        defer { try? FileManager.default.removeItem(at: result) }
        try await expect(result, [(0.4, "⌘S", false), (0.9, "⌘S", false), (1.3, "⌘S", true), (1.9, "⌘S", true)])
    }

    @Test("Keystrokes follow speed changes")
    func speed() async throws {
        let source = try await makeSource()
        defer { try? FileManager.default.removeItem(at: source) }
        let result = try await export(
            source, as: .mp4, keys: [key(1, "⌘S", command: true)],
            speeds: [RecordingEffectSegment(startTime: 0, endTime: 3, payload: .speed(SpeedEffectPayload(rate: 2)))]
        )
        defer { try? FileManager.default.removeItem(at: result) }
        try await expect(result, [(0.4, "⌘S", false), (0.8, "⌘S", true), (1.4, "⌘S", false)])
    }

    @Test("Keystrokes appear while the recorded screen is still", arguments: [ExportFormat.mp4, .gif])
    func stillScreen(format: ExportFormat) async throws {
        let source = try await makeSource(duration: 4, frameTimes: [0, 0.1, 3.8])
        defer { try? FileManager.default.removeItem(at: source) }
        let result = try await export(source, as: format, keys: [key(1, "⌘S", command: true)], duration: 4)
        defer { try? FileManager.default.removeItem(at: result) }
        try await expect(result, [(0.8, "⌘S", false), (1.5, "⌘S", true), (2.2, "⌘S", true), (3, "⌘S", false)])
    }
}
