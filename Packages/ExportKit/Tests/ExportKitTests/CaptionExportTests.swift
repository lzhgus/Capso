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
        duration: Double = 3, quality: ExportQuality = .maximum, trims: [TrimRegion] = [], speeds: [RecordingEffectSegment] = []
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
                captionTimeline: timeline, captionStyle: style, destination: destination, quality: quality
            ), project)
        case .gif:
            return (try await CompositorExporter.exportGIF(
                source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                captionTimeline: timeline, captionStyle: style, destination: destination, quality: quality
            ), project)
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

    @Test("Exact GIF joins stop at half of the budget")
    func gifJoinThreshold() {
        let exact = GIFExporter.FrameBudget(duration: 60, fps: 25, joins: 300)
        #expect(exact.forceJoins)
        #expect(exact.fps == 299.0 / 60)
        #expect(exact.frameCount == 600)
        let dense = GIFExporter.FrameBudget(duration: 60, fps: 25, joins: 301)
        #expect(!dense.forceJoins)
        #expect(dense.fps == 10)
        #expect(dense.frameCount == 600)
    }

    @Test("GIF reserves space for exact joins without exceeding the memory budget",
          arguments: [1, 30, 1500], [false, true])
    func gifFrameBudget(cuts: Int, still: Bool) async throws {
        let duration: Double = cuts == 1 ? 4 : cuts == 30 ? 31 : 150
        let removed: Double = cuts == 1 ? 1 : cuts == 30 ? 0.2 : 1.0 / 30
        let trims = (0..<cuts).map { i in
            let start = cuts == 1500 ? Double(3 * i + 1) / 30 : Double(i) + (cuts == 1 ? 1.025 : 0.425)
            return TrimRegion(startTime: start, endTime: start + removed)
        }
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: duration, width: 320, height: 240,
            frameTimes: still ? [0, 0.1, duration - 0.1] : nil, maxKeyFrameInterval: 1,
            color: { time in (time.truncatingRemainder(dividingBy: 1), 0, 0) }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let out = try await export(
            source, as: .gif, captions: [cue(0.1, 0.3), cue(0.3, duration, "A longer caption")],
            duration: duration, quality: cuts == 1 ? .web : .maximum, trims: trims
        ).url
        defer { try? FileManager.default.removeItem(at: out) }
        let gif = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
        let count = CGImageSourceGetCount(gif)
        let budget = GIFExporter.FrameBudget(
            duration: duration - Double(cuts) * removed, fps: cuts == 1 ? 15 : 25, joins: cuts
        )
        #expect(count <= budget.frameCount)
        #expect(budget.frameCount <= 600)
        var time = 0.0
        var starts = [Double]()
        for index in 0..<count {
            starts.append(time)
            time += try delay(of: index, in: gif)
        }
        // Compare against the movie's actual 600 Hz edit points. Rounding
        // each endpoint independently matters over thousands of edits.
        let expected = trims.reduce(duration) { seconds, trim in
            let start = CMTime(seconds: trim.startTime, preferredTimescale: 600)
            let end = CMTime(seconds: trim.endTime, preferredTimescale: 600)
            return seconds - (end - start).seconds
        }
        #expect(abs(time - expected) <= 0.01, "GIF \(time) expected \(expected), \(count) frames")
        if cuts <= 30 {
            for (index, trim) in trims.enumerated() {
                let join = trim.startTime - Double(index) * removed
                #expect(starts.contains { abs($0 - join) <= 0.006 })
            }
        }
        if cuts == 1 {
            try await expect(out, [(0.05, nil), (0.18, "Hello"), (0.28, "Hello"), (0.38, "A longer caption")])
        }
    }

    @Test("A sub-frame tail after 302 cuts replaces the last pending GIF frame")
    func gifFrameBudgetWithShortTail() async throws {
        let duration = 50.0
        var trims = (0..<301).map { i in
            let start = Double(3 * i + 1) / 30
            return TrimRegion(startTime: start, endTime: start + 1.0 / 30)
        }
        // The compositor extends the final 8 ms to reach the next video tick.
        trims.append(TrimRegion(startTime: 45.01, endTime: 49.992))
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: duration, width: 320, height: 240,
            maxKeyFrameInterval: 1, color: { ($0.truncatingRemainder(dividingBy: 1), 0, 0) }
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let out = try await export(
            source, as: .gif, captions: [cue(0.1, duration)], duration: duration, trims: trims
        ).url
        defer { try? FileManager.default.removeItem(at: out) }
        let gif = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
        let count = CGImageSourceGetCount(gif)
        #expect(count == 600)
        let seconds = try (0..<count).reduce(0.0) { try $0 + delay(of: $1, in: gif) }
        #expect((seconds * 100).rounded() == 3500)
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

    @Test("Cut and muted words are absent from both burned captions and subtitles")
    func suppressedWords() async throws {
        let source = try await makeSource(duration: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        var project = RecordingProject(
            sourceVideoURL: source, videoDuration: 4, videoSize: Self.size, recordingAreaSize: Self.size,
            trimRegions: [TrimRegion(startTime: 1, endTime: 2)], backgroundStyle: BackgroundStyle(enabled: false),
            transcript: Transcript(locale: "en", trackIDs: [0], texts: ["Hi", "removed", "muted", "there"],
                                   times: [0, 1, 1, 2, 2, 3, 3, 4]),
            captions: [cue(0, 4, "Hi removed muted there")], captionStyle: Self.style
        )
        project.effectSegments = [.init(startTime: 2, endTime: 3, payload: .speed(.init(rate: 2, muteAudio: true)))]
        let visible = project.visibleCaptions
        let file = SubtitleFileCodec.remapForExport(visible, speedMap: project.speedMap)
        #expect(file.map(\.text) == ["Hi there"])
        let url = try await export(source, as: .mp4, captions: visible, duration: 4,
                                   trims: project.trimRegions, speeds: project.effectSegments).url
        defer { try? FileManager.default.removeItem(at: url) }
        try await expect(url, [(0.5, "Hi there"), (2.0, "Hi there")])
    }
}

extension CaptionExportTests {
    @Test("Independent captions remain burned into a muted speed segment")
    func independentCaptions() async throws {
        let source = try await makeSource()
        defer { try? FileManager.default.removeItem(at: source) }
        var project = RecordingProject(
            sourceVideoURL: source, videoDuration: 3, videoSize: Self.size, recordingAreaSize: Self.size,
            captions: [cue(0, 3, "Chapter one")], captionStyle: Self.style
        )
        project.effectSegments = [.init(startTime: 0, endTime: 3, payload: .speed(.init(rate: 2, muteAudio: true)))]
        let url = try await export(source, as: .mp4, captions: project.visibleCaptions, speeds: project.effectSegments).url
        defer { try? FileManager.default.removeItem(at: url) }
        try await expect(url, [(0.5, "Chapter one"), (1, "Chapter one")])
    }
}

extension CaptionExportTests {
    @Test func generatedCaptionsWithoutTranscript() async throws {
        let source = try await makeSource()
        defer { try? FileManager.default.removeItem(at: source) }
        let speech = CaptionCue(startTime: 0, endTime: 2, text: "Hello", recognizedText: "Hello")
        var project = RecordingProject(
            sourceVideoURL: source, videoDuration: 3, videoSize: Self.size, recordingAreaSize: Self.size,
            captions: [speech, cue(2, 3, "Chapter one")], captionStyle: Self.style
        )
        project.effectSegments = [.init(startTime: 0, endTime: 3, payload: .speed(.init(rate: 2, muteAudio: true)))]
        let url = try await export(source, as: .mp4, captions: project.visibleCaptions, speeds: project.effectSegments).url
        defer { try? FileManager.default.removeItem(at: url) }
        try await expect(url, [(0.5, nil), (1.25, "Chapter one")])
    }
}
