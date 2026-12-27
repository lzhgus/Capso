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

    /// Defaults to a centred arrow, then an I-beam from 1 s on.
    private func export(
        _ source: URL, as format: ExportFormat, scale: Double, sprites: CursorSpriteBank? = nil,
        events: [CursorEvent]? = nil, motion: SmoothedCursorTimeline? = nil, zoom: ZoomInterpolator? = nil
    ) async throws -> URL {
        let project = RecordingProject(
            sourceVideoURL: source, cursorScale: scale,
            videoDuration: try await AVURLAsset(url: source).load(.duration).seconds,
            videoSize: Self.size, recordingAreaSize: Self.size, backgroundStyle: BackgroundStyle(enabled: false)
        )
        let timeline = motion ?? SmoothedCursorTimeline(xs: [0.5, 0.5], ys: [0.5, 0.5], sampleInterval: 2, duration: 2)
        let provider = CursorOverlayProvider(events: events ?? [
            CursorEvent(timestamp: 0, x: 0.5, y: 0.5, type: .move, shape: .arrow),
            CursorEvent(timestamp: 1, x: 0.5, y: 0.5, type: .move, shape: .iBeam),
        ])
        let destination = temporaryURL(format.rawValue)
        switch format {
        case .mp4:
            return try await CompositorExporter.export(
                source: source, project: project, cursorTimeline: timeline, zoomInterpolator: zoom,
                cursorSprites: sprites, cursorOverlayProvider: provider, destination: destination, quality: .maximum
            )
        case .gif:
            return try await CompositorExporter.exportGIF(
                source: source, project: project, cursorTimeline: timeline, zoomInterpolator: zoom,
                cursorSprites: sprites, cursorOverlayProvider: provider, destination: destination, quality: .maximum
            )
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

    @Test("Click ripples animate between sparse screen samples", arguments: [ExportFormat.mp4, .gif])
    func sparseClicks(format: ExportFormat) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 9, width: 320, height: 240,
            frameTimes: [0, 0.03, 0.062, 0.093, 0.123, 1.147, 8.983]
        ) { _ in (1, 1, 1) }
        defer { try? FileManager.default.removeItem(at: source) }
        let marks = [1.216, 3.114, 5.015]
        let events = marks.map { CursorEvent(timestamp: $0, x: 0.5, y: 0.5, type: .leftClick) }
        let result = try await export(source, as: format, scale: 1, events: events)
        defer { try? FileManager.default.removeItem(at: result) }
        if format == .mp4 {
            let frames = try await times(in: result)
            #expect(frames.count < 75)
            #expect(frames.filter { $0 > 6 && $0 < 8 }.isEmpty)
            for mark in marks {
                #expect(frames.filter { $0 >= mark && $0 < mark + 0.4 }.count >= 11)
            }
        }
        for mark in marks {
            let before = try await bluePixels(in: result, at: mark - 0.1)
            let during = try await bluePixels(in: result, at: mark + 0.22)
            let after = try await bluePixels(in: result, at: mark + 0.55)
            #expect(before < 10 && during > 100 && after < 10)
        }
    }

    @Test("An off-grid blur on continuous 60 fps footage keeps every source presentation time")
    func continuousMask() async throws {
        let samples = [0.0] + (0..<117).map { 0.036667 + Double($0) / 60 }
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240,
            frameTimes: samples, centerStripe: true
        )
        let project = RecordingProject(sourceVideoURL: source, videoDuration: 2, videoSize: Self.size,
            recordingAreaSize: Self.size, backgroundStyle: BackgroundStyle(enabled: false))
        let dest = temporaryURL("mp4")
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }
        let motion = SmoothedCursorTimeline(xs: [0.1, 0.9], ys: [0.5, 0.5], sampleInterval: 2, duration: 2)
        _ = try await CompositorExporter.export(
            source: source, project: project, cursorTimeline: motion, zoomInterpolator: nil,
            blurEffects: [.init(startTime: 0.432, endTime: 1.432, payload: .blur(.init()))],
            destination: dest, quality: .maximum
        )
        let expected = try await times(in: source)
        let actual = try await times(in: dest)
        #expect(actual == expected)
    }

    @Test("Isolated dropped frames keep their source timing with a moving pointer at 60 fps")
    func droppedFrame() async throws {
        let samples = (0..<120).filter { $0 != 30 && $0 != 90 }.map { Double($0) / 60 }
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240, frameTimes: samples
        ) { _ in (1, 1, 1) }
        defer { try? FileManager.default.removeItem(at: source) }
        let motion = SmoothedCursorTimeline(xs: [0.1, 0.9], ys: [0.5, 0.5], sampleInterval: 2, duration: 2)
        let result = try await export(source, as: .mp4, scale: 1, events: [], motion: motion)
        defer { try? FileManager.default.removeItem(at: result) }

        let frames = try await times(in: result)
        // Compare actual presentation timestamps, including the container's timebase rounding.
        let reference = try await export(source, as: .mp4, scale: 1, events: [])
        defer { try? FileManager.default.removeItem(at: reference) }
        let sourceTiming = try await times(in: reference)
        #expect(frames.count == samples.count)
        #expect(frames == sourceTiming)
    }

    @Test("A held sample longer than a tenth of a second still animates at 60 fps")
    func heldFrame() async throws {
        let samples = (0..<120).filter { !(30...39).contains($0) }.map { Double($0) / 60 }
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240, frameTimes: samples
        ) { _ in (1, 1, 1) }
        defer { try? FileManager.default.removeItem(at: source) }
        let motion = SmoothedCursorTimeline(xs: [0.1, 0.9], ys: [0.5, 0.5], sampleInterval: 2, duration: 2)
        let result = try await export(source, as: .mp4, scale: 1, events: [], motion: motion)
        defer { try? FileManager.default.removeItem(at: result) }

        let frames = try await times(in: result)
        try #require(frames.count == 120)
        for (index, time) in frames.enumerated() {
            #expect(abs(time - Double(index) / 60) < 0.000_001)
        }
        let left = try await darkPixels(in: result, at: 0.50)
        let right = try await darkPixels(in: result, at: 0.65)
        let start = try #require(left.map(\.x).min())
        let end = try #require(right.map(\.x).min())
        #expect(end - start > 15)
    }

    @Test("An unmoving cursor keeps sparse source timing, but a moving one crosses the gap")
    func sparseMotion() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240, frameTimes: [0, 1.97]
        ) { _ in (1, 1, 1) }
        defer { try? FileManager.default.removeItem(at: source) }
        let still = try await export(source, as: .mp4, scale: 1, events: [])
        defer { try? FileManager.default.removeItem(at: still) }
        #expect(try await times(in: still).count == 2)

        let moving = SmoothedCursorTimeline(xs: [0.25, 0.75], ys: [0.5, 0.5], sampleInterval: 2, duration: 2)
        let result = try await export(source, as: .mp4, scale: 1, events: [], motion: moving)
        defer { try? FileManager.default.removeItem(at: result) }
        let early = try await darkPixels(in: result, at: 0.25)
        let late = try await darkPixels(in: result, at: 1.75)
        #expect(try #require(early.map(\.x).min()) < -50)
        #expect(try #require(late.map(\.x).min()) > 50)
        #expect(try await times(in: result).count == 60)
    }

    @Test("Zoom ramps continue between screen samples", arguments: [ExportFormat.mp4, .gif])
    func sparseZoom(format: ExportFormat) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240, frameTimes: [0, 1.97], centerStripe: true
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let zoom = ZoomInterpolator(segments: [
            ZoomSegment(startTime: 0.2, endTime: 1.8, zoomLevel: 2, focusMode: .manual(x: 0.5, y: 0.5))
        ], frameSize: Self.size)
        let result = try await export(source, as: format, scale: 1, events: [], zoom: zoom)
        defer { try? FileManager.default.removeItem(at: result) }
        func stripe(at time: Double) async throws -> Int {
            let row = try await darkPixels(in: result, at: time).filter { $0.y == -80 }
            return 320 - row.count
        }
        let initial = try await stripe(at: 0.1)
        let ramp = try await stripe(at: 0.62)
        let peak = try await stripe(at: 1)
        let end = try await stripe(at: 1.95)
        #expect(initial < ramp && ramp < peak)
        #expect(abs(initial - end) <= 1)
    }

    private func times(in url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        try #require(reader.startReading())
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() { times.append(sample.outputPresentationTimeStamp.seconds) }
        try #require(reader.status == .completed)
        return times
    }

    private func bluePixels(in url: URL, at time: Double) async throws -> Int {
        let image = try await image(in: url, at: time)
        var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
        return try rgba.withUnsafeMutableBytes { pixels in
            let context = try #require(CGContext(
                data: pixels.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(origin: .zero, size: Self.size))
            return stride(from: 0, to: pixels.count, by: 4).count {
                Int(pixels[$0 + 2]) - Int(pixels[$0]) > 20
            }
        }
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
