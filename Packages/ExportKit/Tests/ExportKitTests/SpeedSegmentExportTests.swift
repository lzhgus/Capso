import AVFoundation
import CoreImage
import Foundation
import ImageIO
import SharedKit
import Testing

@testable import EditorKit
@testable import ExportKit

@Suite("Speed segment export", .serialized)
struct SpeedSegmentExportTests {
    private static let size = CGSize(width: 320, height: 240)

    private func speed(
        _ start: Double, _ end: Double, _ rate: Double, mute: Bool = false
    ) -> RecordingEffectSegment {
        RecordingEffectSegment(
            startTime: start, endTime: end, payload: .speed(SpeedEffectPayload(rate: rate, muteAudio: mute))
        )
    }

    private func temporaryURL(_ ext: String = "mp4") -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("capso-speed-\(UUID().uuidString).\(ext)")
    }

    /// Four seconds of a 440 Hz tone, red until 2 s and blue after that.
    private func makeSource(
        audioTracks: Int = 1, transform: CGAffineTransform = .identity, frameTimes: [Double]? = nil
    ) async throws -> URL {
        try await DualAudioFixture.make(
            audioTrackCount: audioTracks, durationSeconds: 4, width: 320, height: 240,
            transform: transform, frameTimes: frameTimes,
            color: { $0 < 2 ? (1, 0, 0) : (0, 0, 1) },
            audio: { _, time in Float(0.3 * sin(2 * .pi * 440 * time)) }
        )
    }

    private func export(
        _ source: URL, _ speeds: [RecordingEffectSegment], composited: Bool, trims: [TrimRegion] = []
    ) async throws -> URL {
        guard composited else {
            return try await CutExporter.exportMP4(
                source: source, trimRegions: trims, speedSegments: speeds, quality: .maximum,
                destination: temporaryURL()
            )
        }
        var project = RecordingProject(
            sourceVideoURL: source, showsCursor: false, videoDuration: 4, videoSize: Self.size,
            recordingAreaSize: Self.size, trimRegions: trims,
            backgroundStyle: BackgroundStyle(enabled: true, padding: 20)
        )
        project.effectSegments = speeds
        return try await CompositorExporter.export(
            source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
            destination: temporaryURL(), quality: .maximum
        )
    }

    private func duration(of url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    /// Relative to the first frame, as compressed samples carry the encoder's reordering delay.
    private func frameTimes(of url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 {
                times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
            }
        }
        let first = try #require(times.min())
        return times.map { $0 - first }.sorted()
    }

    /// Mono samples at 48 kHz.
    private func samples(of url: URL, from start: Double, to end: Double) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 48_000),
            end: CMTime(seconds: end, preferredTimescale: 48_000)
        )
        #expect(reader.startReading())
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            samples += try block.dataBytes().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        try #require(!samples.isEmpty)
        return samples
    }

    private func rms(_ samples: [Float]) -> Double {
        (samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count)).squareRoot()
    }

    private func frequency(_ samples: [Float]) -> Double {
        let rises = zip(samples, samples.dropFirst()).count { $0 < 0 && $1 >= 0 }
        return Double(rises) / (Double(samples.count) / 48_000)
    }

    private func image(in url: URL, at time: Double) async throws -> CGImage {
        if url.pathExtension == "gif" {
            let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let delays = try gifDelays(url)
            var index = 0
            var end = delays[0]
            while end <= time, index + 1 < delays.count {
                index += 1
                end += delays[index]
            }
            return try #require(CGImageSourceCreateImageAtIndex(gif, index, nil))
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.appliesPreferredTrackTransform = true
        return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    private func gifDelays(_ url: URL) throws -> [Double] {
        let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try (0..<CGImageSourceGetCount(gif)).map { index in
            let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
            let info = try #require(properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            return info[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0
        }
    }

    /// RGB pixels from the top left, row by row.
    private func pixels(of image: CGImage) throws -> [(r: Int, g: Int, b: Int)] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 0, to: bytes.count, by: 4).map { (Int(bytes[$0]), Int(bytes[$0 + 1]), Int(bytes[$0 + 2])) }
    }

    private func isCenterRed(_ url: URL, at time: Double) async throws -> Bool {
        let image = try await image(in: url, at: time)
        let center = try pixels(of: image)[image.height / 2 * image.width + image.width / 2]
        #expect(max(center.r, center.b) > 190 && min(center.r, center.b) < 80, "\(center)")
        return center.r > center.b
    }

    // MARK: - Duration and frames

    @Test("A composited movie keeps every video timestamp alongside audio", arguments: [30, 60])
    func compositedFrameTiming(fps: Int) async throws {
        let times = (0..<(4 * fps)).map { Double($0) / Double(fps) }
        let source = try await makeSource(frameTimes: times)
        let result = try await export(source, [], composited: true)
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }

        let timestamps = try await frameTimes(of: result)
        #expect(timestamps.count == times.count)
        // The writer rounds timestamps to its 600 Hz timebase.
        #expect(zip(timestamps, times).allSatisfy { abs($0 - $1) <= 1.0 / 600 + 1e-9 })
        let asset = AVURLAsset(url: result)
        let video = try await SourceVideo.load(from: asset)
        #expect(abs(video.fps - Double(fps)) < 0.01)
        let videoRange = try await video.track.load(.timeRange)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let audio = try #require(audioTracks.first)
        let audioRange = try await audio.load(.timeRange)
        #expect(abs((videoRange.start - audioRange.start).seconds) < 0.025)
        #expect(abs((videoRange.end - audioRange.end).seconds) < 0.025)
    }

    @Test("The output is as long as the speeds make it, at the source's frame rate", arguments: [
        (2.0, 3.0), (0.5, 6.0), (4.0, 2.5), (1.25, 3.6),
    ], [false, true])
    func duration(expected: (rate: Double, duration: Double), composited: Bool) async throws {
        let source = try await makeSource(audioTracks: 2)
        let result = try await export(source, [speed(1, 3, expected.rate)], composited: composited)
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }

        #expect(abs(try await duration(of: result) - expected.duration) < 0.1)
        #expect(try await AVURLAsset(url: result).loadTracks(withMediaType: .audio).count == 1)
        let times = try await frameTimes(of: result)
        // Without effects to render, slow motion shows each source frame once, for longer.
        let frames = composited || expected.rate > 1 ? expected.duration * 30 : 4 * 30
        #expect(abs(Double(times.count) - frames) <= 2, "\(times.count)")
        let gaps = zip(times, times.dropFirst()).map { $1 - $0 }
        let longestGap = frames < expected.duration * 30 ? 2.0 / 30 : 1.0 / 30
        #expect(gaps.allSatisfy { $0 > 0.031 && $0 < longestGap + 0.002 })

        // Source 2 s, halfway through the segment, is where red turns to blue.
        let change = 1 + 1 / expected.rate
        #expect(try await isCenterRed(result, at: change - 0.08))
        #expect(try await !isCenterRed(result, at: change + 0.08))
    }

    @Test("Frames of a recording with long still stretches aren't reduced to its average rate")
    func sparseSource() async throws {
        // 30 fps movement for half a second, and nothing else.
        let source = try await makeSource(frameTimes: (0..<15).map { Double($0) / 30 } + [3.5])
        let result = try await export(source, [speed(1, 3, 2)], composited: false)
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(try await frameTimes(of: result).count { $0 < 0.49 } >= 14)
        #expect(abs(try await duration(of: result) - 3) < 0.1)
    }

    @Test("A cut inside a sped-up part removes its share")
    func speedAndCut() async throws {
        let source = try await makeSource()
        let result = try await export(
            source, [speed(1, 3, 2)], composited: true, trims: [TrimRegion(startTime: 1.5, endTime: 2.5)]
        )
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(abs(try await duration(of: result) - 2.5) < 0.1)
        #expect(try await isCenterRed(result, at: 1.18))
        #expect(try await !isCenterRed(result, at: 1.32))
    }

    @Test("A rotated source stays upright")
    func rotatedSource() async throws {
        let source = try await makeSource(
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 240, ty: 0)
        )
        let result = try await export(source, [speed(1, 3, 2)], composited: false)
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }
        let video = try await SourceVideo.load(from: AVURLAsset(url: result))
        #expect(video.displaySize == CGSize(width: 240, height: 320))
        #expect(try await isCenterRed(result, at: 0.5))
    }

    // MARK: - Audio

    @Test("Voices keep their pitch", arguments: [0.5, 2.0, 4.0])
    func pitch(rate: Double) async throws {
        let source = try await makeSource()
        let result = try await export(source, [speed(1, 3, rate)], composited: false)
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }
        let changed = try await samples(of: result, from: 1.1, to: 1 + 2 / rate - 0.1)
        #expect(abs(frequency(changed) - 440) < 15, "\(frequency(changed))")
        #expect(rms(changed) > 0.1, "\(rms(changed))")
    }

    @Test("Muting a segment silences only that segment", arguments: [1.0, 2.0], [false, true])
    func mutedSegment(rate: Double, composited: Bool) async throws {
        let source = try await makeSource(audioTracks: 2)
        let result = try await export(source, [speed(1, 3, rate, mute: true)], composited: composited)
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }

        let end = 1 + 2 / rate
        #expect(abs(try await duration(of: result) - (end + 1)) < 0.1)
        let before = rms(try await samples(of: result, from: 0.1, to: 0.9))
        let muted = rms(try await samples(of: result, from: 1.1, to: end - 0.1))
        let after = rms(try await samples(of: result, from: end + 0.1, to: end + 0.9))
        #expect(before > 0.2 && after > 0.2, "\(before) \(after)")
        #expect(muted < 0.005, "\(muted)")
    }

    @Test("Muting the first segment keeps the rest in sync")
    func mutedStart() async throws {
        let source = try await makeSource()
        let result = try await export(source, [speed(0, 2, 2, mute: true)], composited: false)
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(rms(try await samples(of: result, from: 0.1, to: 0.9)) < 0.005)
        #expect(rms(try await samples(of: result, from: 1.1, to: 2.9)) > 0.2)
    }

    @Test("Muting the whole recording leaves out the audio track")
    func mutedEverywhere() async throws {
        let source = try await makeSource()
        let result = try await export(source, [speed(0, 4, 1, mute: true)], composited: false)
        defer { [source, result].forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(try await AVURLAsset(url: result).loadTracks(withMediaType: .audio).isEmpty)
        #expect(abs(try await duration(of: result) - 4) < 0.1)
    }

    // MARK: - Effects

    @Test("Zoom, cursor and camera follow the source through a speed change", arguments: [ExportFormat.mp4, .gif])
    func effectsStayInSync(format: ExportFormat) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 1, durationSeconds: 4, width: 320, height: 240, color: { _ in (1, 1, 1) }
        )
        let camera = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 4, width: 320, height: 240, color: { $0 < 2 ? (1, 0, 0) : (0, 0, 1) }
        )
        let destination = temporaryURL(format.rawValue)
        defer { [source, camera, destination].forEach { try? FileManager.default.removeItem(at: $0) } }

        // The cursor is a black square that jumps to the centre at 2 s, and the zoom begins at 2.5 s.
        let cursorTimeline = SmoothedCursorTimeline(
            xs: (0...40).map { $0 < 20 ? 0.25 : 0.5 }, ys: Array(repeating: 0.5, count: 41),
            sampleInterval: 0.1, duration: 4
        )
        let zoom = ZoomInterpolator(
            segments: [ZoomSegment(startTime: 2.5, endTime: 5, zoomLevel: 2, focusMode: .manual(x: 0.5, y: 0.5))],
            frameSize: Self.size
        )
        let square = SendableCIImage(CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 40, height: 40)))
        var project = RecordingProject(
            sourceVideoURL: source, cameraVideoURL: camera, videoDuration: 4,
            videoSize: Self.size, recordingAreaSize: Self.size, backgroundStyle: BackgroundStyle(enabled: false),
            cameraOverlay: CameraOverlayStyle(shape: .square, sizeFraction: 0.2, shadowEnabled: false)
        )
        project.effectSegments = [speed(1, 3, 2)]

        switch format {
        case .mp4:
            _ = try await CompositorExporter.export(
                source: source, project: project, cursorTimeline: cursorTimeline, zoomInterpolator: zoom,
                cursorImage: square, destination: destination, quality: .maximum
            )
            #expect(abs(try await duration(of: destination) - 3) < 0.1)
            #expect(abs(try await frameTimes(of: destination).count - 90) <= 2)
        case .gif:
            _ = try await CompositorExporter.exportGIF(
                source: source, project: project, cursorTimeline: cursorTimeline, zoomInterpolator: zoom,
                cursorImage: square, destination: destination, quality: .maximum
            )
            #expect(abs(try gifDelays(destination).reduce(0, +) - 3) < 0.1)
        }

        // Output 1.4 s is source 1.8 s, 1.6 s is 2.2 s, and 2.4 s is 3.4 s.
        for (time, isMoved, isZoomed) in [(1.4, false, false), (1.6, true, false), (2.4, true, true)] {
            let image = try await image(in: destination, at: time)
            let pixels = try pixels(of: image)
            let black = pixels.indices.filter { pixels[$0].r < 60 && pixels[$0].g < 60 && pixels[$0].b < 60 }
            try #require(!black.isEmpty)
            let x = Double(black.map { $0 % image.width }.reduce(0, +)) / Double(black.count)
            #expect((x > 120) == isMoved, "\(time) \(x)")
            #expect((black.count > 3200) == isZoomed, "\(time) \(black.count)")
            let red = pixels.count { $0.r > 190 && $0.g < 80 && $0.b < 80 }
            let blue = pixels.count { $0.b > 190 && $0.r < 80 && $0.g < 80 }
            #expect(isMoved ? blue > 1000 && red == 0 : red > 1000 && blue == 0, "\(time) \(red) \(blue)")
        }
    }

    @Test("A GIF without other effects changes speed too")
    func plainGIF() async throws {
        let source = try await makeSource(audioTracks: 0)
        let destination = temporaryURL("gif")
        defer { [source, destination].forEach { try? FileManager.default.removeItem(at: $0) } }
        _ = try await CutExporter.exportGIF(
            source: source, trimRegions: [], speedSegments: [speed(1, 3, 2)], quality: .maximum,
            destination: destination
        )
        #expect(abs(try gifDelays(destination).reduce(0, +) - 3) < 0.1)
        #expect(try await isCenterRed(destination, at: 1.4))
        #expect(try await !isCenterRed(destination, at: 1.6))
    }

    // MARK: - Timeline

    @Test("Source times run at the segment's speed and don't reach back across its start")
    func sourceTimes() {
        let timeline = CompositionTimeline(keptRanges: [.init(start: 0, end: 4)], speedSegments: [speed(1, 3, 2)])
        #expect(timeline.totalDuration == 3)
        #expect(timeline.segments.map(\.sourceDuration) == [1, 2, 1])
        #expect([0.5, 1, 1.5, 2, 2.5, 9].map(timeline.sourceTime) == [0.5, 1, 2, 3, 3.5, 4])
        #expect(timeline.previousSourceTime(forCompositionTime: 1.5, frameDuration: 0.25) == 1.5)
        #expect(timeline.previousSourceTime(forCompositionTime: 1.125, frameDuration: 0.25) == 1)
        #expect(timeline.previousSourceTime(forCompositionTime: 2.125, frameDuration: 0.25) == 3)
    }

    @Test("Only a source at its own speed and with its audio counts as unmodified")
    func fullUnmodified() {
        func isUnmodified(_ speeds: [RecordingEffectSegment]) -> Bool {
            CompositionTimeline(keptRanges: [.init(start: 0, end: 4)], speedSegments: speeds)
                .isFullUnmodified(sourceDuration: 4)
        }
        #expect(isUnmodified([]))
        #expect(isUnmodified([speed(1, 2, 1)]))
        #expect(!isUnmodified([speed(0, 4, 2)]))
        #expect(!isUnmodified([speed(0, 4, 1, mute: true)]))
    }

    @Test("The composition's tracks line up with the timeline, also where audio starts late")
    func compositionMatchesTimeline() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 4, audioRange: 0.7...3.3)
        defer { try? FileManager.default.removeItem(at: source) }
        let built = try await CompositionTimeline.buildComposition(
            from: AVURLAsset(url: source), keptRanges: [.init(start: 0, end: 1.9), .init(start: 2.2, end: 4)],
            speedSegments: [speed(0.4, 1.1, 1.5), speed(1.3, 1.7, 4, mute: true), speed(2.5, 3.6, 0.5)]
        )
        #expect(abs(built.composition.duration.seconds - built.timeline.totalDuration) < 0.001)
        #expect(built.duration.seconds == built.timeline.totalDuration)

        for track in built.composition.tracks {
            var checked = 0
            for segment in track.segments where !segment.isEmpty {
                let mapping = segment.timeMapping
                let middle = (mapping.target.start.seconds + mapping.target.end.seconds) / 2
                let source = (mapping.source.start.seconds + mapping.source.end.seconds) / 2
                #expect(abs(built.timeline.sourceTime(forCompositionTime: middle) - source) < 0.001)
                checked += 1
            }
            #expect(checked >= 5)
        }
    }
}
