import AVFoundation
import CoreImage
import Foundation
import ImageIO
import SharedKit
import Testing

@testable import EditorKit
@testable import ExportKit

// Serialized so parallel VideoToolbox sessions don't contend on CI runners.
@Suite("Single-pass export", .serialized)
struct SinglePassExportTests {
    private static let cut = [TrimRegion(startTime: 0.5, endTime: 1.0)]

    private static func redGreenBlue(_ time: Double) -> (r: Double, g: Double, b: Double) {
        if time < 0.5 { return (1, 0, 0) }
        if time < 1.0 { return (0, 1, 0) }
        return (0, 0, 1)
    }

    private func temporaryURL(_ ext: String = "mp4") -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-single-pass-\(UUID().uuidString).\(ext)")
    }

    private func project(
        source: URL,
        duration: Double = 2,
        trims: [TrimRegion] = cut,
        background: Bool = true
    ) -> RecordingProject {
        var style = BackgroundStyle.default
        style.enabled = background
        style.padding = 20
        return RecordingProject(
            sourceVideoURL: source,
            showsCursor: false,
            videoDuration: duration,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            trimRegions: trims,
            backgroundStyle: style
        )
    }

    private var zoom: ZoomInterpolator {
        ZoomInterpolator(
            segments: [ZoomSegment(startTime: 1.0, endTime: 1.8, focusMode: .manual(x: 0.5, y: 0.5))],
            frameSize: CGSize(width: 160, height: 120)
        )
    }

    private let blur = [RecordingEffectSegment(startTime: 1.0, endTime: 2.0, payload: .blur(BlurEffectPayload()))]

    private struct Media {
        let duration: Double
        let displaySize: CGSize
        let codec: CMVideoCodecType
        let videoTracks: Int
        let audioTracks: Int
    }

    private func inspect(_ url: URL) async throws -> Media {
        let asset = AVURLAsset(url: url)
        let video = try await SourceVideo.load(from: asset)
        return Media(
            duration: try await asset.load(.duration).seconds,
            displaySize: video.displaySize,
            codec: try #require(video.mediaSubType),
            videoTracks: try await asset.loadTracks(withMediaType: .video).count,
            audioTracks: try await asset.loadTracks(withMediaType: .audio).count
        )
    }

    /// Centre pixel as (r, g, b) in 0–255.
    private func color(of url: URL, at time: Double) async throws -> [Int] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.appliesPreferredTrackTransform = true
        let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        return try centerColor(image)
    }

    private func centerColor(_ image: CGImage) throws -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(
            x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height
        ))
        return pixel.prefix(3).map(Int.init)
    }

    private func expectRed(_ c: [Int]) { #expect(c[0] > 200 && c[1] < 70 && c[2] < 70, "\(c)") }
    private func expectBlue(_ c: [Int]) { #expect(c[2] > 200 && c[0] < 70 && c[1] < 70, "\(c)") }

    // MARK: - Compositing + cut

    @Test("Compositing and a cut export together", arguments: [
        (VideoCodec.h264, kCMVideoCodecType_H264),
        (.hevc, kCMVideoCodecType_HEVC),
    ])
    func compositedCut(codec: VideoCodec, subType: CMVideoCodecType) async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 2, color: Self.redGreenBlue)
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CompositorExporter.export(
            source: source, project: project(source: source), cursorTimeline: nil,
            zoomInterpolator: zoom, blurEffects: blur,
            destination: dest, quality: .maximum, codec: codec
        )

        let media = try await inspect(dest)
        #expect(media.codec == subType)
        #expect(media.videoTracks == 1)
        #expect(media.audioTracks == 1)
        #expect(media.displaySize == CGSize(width: 200, height: 160))
        #expect(abs(media.duration - 1.5) < 0.05)
        expectRed(try await color(of: dest, at: 14.0 / 30))
        expectBlue(try await color(of: dest, at: 0.5))
    }

    @Test("A silent recording exports without an audio track")
    func silentComposited() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 2)
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CompositorExporter.export(
            source: source, project: project(source: source), cursorTimeline: nil,
            zoomInterpolator: nil, destination: dest, quality: .maximum
        )
        let media = try await inspect(dest)
        #expect(media.videoTracks == 1)
        #expect(media.audioTracks == 0)
        #expect(abs(media.duration - 1.5) < 0.05)
    }

    @Test("Effects are sampled at source time after a cut")
    func effectsUseSourceTime() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 2) { _ in (1, 1, 1) }
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        // A cursor overlay centred on the frame only from source 1.0s on, painted
        // black, makes the sampled source time visible in the centre pixel.
        let timeline = SmoothedCursorTimeline(
            xs: [0, 0, 0.5, 0.5, 0.5], ys: [0, 0, 0.5, 0.5, 0.5], sampleInterval: 0.5, duration: 2
        )
        let cursor = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 60, height: 60))
        _ = try await CompositorExporter.export(
            source: source, project: project(source: source, background: false),
            cursorTimeline: timeline, zoomInterpolator: nil,
            cursorImage: SendableCIImage(cursor),
            destination: dest, quality: .maximum
        )
        let before = try await color(of: dest, at: 0.2)
        let after = try await color(of: dest, at: 0.5)
        #expect(before[0] > 200, "\(before)")
        #expect(after[0] < 60, "\(after)")
    }

    @Test("Composited output scales to the quality's box")
    func compositedScaling() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 0, width: 1600, height: 1000) { _ in (0, 0, 1) }
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CompositorExporter.export(
            source: source, project: project(source: source, trims: []), cursorTimeline: nil,
            zoomInterpolator: nil, destination: dest, quality: .web
        )
        #expect(try await inspect(dest).displaySize == CGSize(width: 1136, height: 720))
        expectBlue(try await color(of: dest, at: 0.2))
    }

    // MARK: - Motion blur

    @Test("Motion blur softens frames in a zoom ramp and leaves still ones alone", arguments: [ExportFormat.mp4, .gif])
    func motionBlur(format: ExportFormat) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 640, height: 480
        ) { _ in (1, 1, 1) }
        let sharp = temporaryURL(format.rawValue), blurred = temporaryURL(format.rawValue)
        defer { [source, sharp, blurred].forEach { try? FileManager.default.removeItem(at: $0) } }

        // A black square away from the centre gives the zoom hard edges to blur.
        let timeline = SmoothedCursorTimeline(xs: [0.6, 0.6], ys: [0.4, 0.4], sampleInterval: 2, duration: 2)
        let square = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 60, height: 60))
        let zoom = ZoomInterpolator(
            segments: [ZoomSegment(startTime: 0.5, endTime: 2, zoomLevel: 2, focusMode: .manual(x: 0.5, y: 0.5))],
            frameSize: CGSize(width: 640, height: 480)
        )
        for (dest, level) in [(sharp, MotionBlurLevel.off), (blurred, .high)] {
            var project = project(source: source, trims: [], background: false)
            project.motionBlur = level
            switch format {
            case .mp4:
                _ = try await CompositorExporter.export(
                    source: source, project: project, cursorTimeline: timeline, zoomInterpolator: zoom,
                    cursorImage: SendableCIImage(square), destination: dest, quality: .maximum
                )
                let media = try await inspect(dest)
                #expect(media.codec == kCMVideoCodecType_H264)
                #expect(abs(media.duration - 2) < 0.05)
            case .gif:
                _ = try await CompositorExporter.exportGIF(
                    source: source, project: project, cursorTimeline: timeline, zoomInterpolator: zoom,
                    cursorImage: SendableCIImage(square), destination: dest, quality: .maximum
                )
            }
        }

        // Before the zoom, halfway up the 0.75 s ramp, and fully zoomed in.
        let before = try await greyPixels(sharp, blurred, format, at: 0.2)
        let ramp = try await greyPixels(sharp, blurred, format, at: 0.875)
        let held = try await greyPixels(sharp, blurred, format, at: 1.25)
        #expect(ramp.blurred > ramp.sharp + 1000, "\(ramp)")
        #expect(abs(before.blurred - before.sharp) < 100, "\(before)")
        #expect(abs(held.blurred - held.sharp) < 100, "\(held)")
    }

    private func greyPixels(
        _ sharp: URL, _ blurred: URL, _ format: ExportFormat, at time: Double
    ) async throws -> (sharp: Int, blurred: Int) {
        (try await greyPixels(sharp, format, at: time), try await greyPixels(blurred, format, at: time))
    }

    /// How many pixels are neither black nor white.
    private func greyPixels(_ url: URL, _ format: ExportFormat, at time: Double) async throws -> Int {
        let image: CGImage
        if format == .gif {
            let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let index = Int(time / (try totalDelay(of: gif)) * Double(CGImageSourceGetCount(gif)))
            image = try #require(CGImageSourceCreateImageAtIndex(gif, index, nil))
        } else {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height)
        let context = try #require(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels.count { (40...215).contains($0) }
    }

    // MARK: - Audio mix

    @Test("Both audio tracks are audible in the mixed track", arguments: VideoCodec.allCases)
    func mixKeepsBothTracks(codec: VideoCodec) async throws {
        // Each half of the recording has sound on only one of the two tracks.
        let source = try await DualAudioFixture.make(durationSeconds: 2, audio: { track, time in
            guard track == (time < 1 ? 0 : 1) else { return 0 }
            return Float(0.5 * sin(2 * .pi * (track == 0 ? 440 : 880) * time))
        })
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CompositorExporter.export(
            source: source, project: project(source: source), cursorTimeline: nil,
            zoomInterpolator: nil, destination: dest, quality: .maximum, codec: codec
        )
        #expect(try await inspect(dest).audioTracks == 1)

        // Source 0.5–1.0 s is cut, so the second track takes over at 0.5 s.
        let first = try await rms(of: dest, from: 0.1, to: 0.4)
        let second = try await rms(of: dest, from: 0.6, to: 1.4)
        #expect(first > 0.2, "\(first)")
        #expect(second > 0.2, "\(second)")
    }

    private static func tone(_ track: Int, _ time: Double) -> Float {
        Float(0.5 * sin(2 * .pi * (track == 0 ? 440 : 880) * time))
    }

    @Test("Muting a track silences only that track", arguments: [false, true])
    func mutedTrack(composited: Bool) async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 2, audio: { track, time in
            track == (time < 1 ? 0 : 1) ? Self.tone(track, time) : 0
        })
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }
        let mix = [
            AudioTrackMix(id: 0, label: "System Audio"),
            AudioTrackMix(id: 1, label: "Microphone", isMuted: true),
        ]

        if composited {
            _ = try await CompositorExporter.export(
                source: source, project: project(source: source), cursorTimeline: nil,
                zoomInterpolator: nil, destination: dest, quality: .maximum, audioMix: mix
            )
        } else {
            _ = try await VideoExporter.export(source: source, options: ExportOptions(
                format: .mp4, quality: .maximum, destination: dest, audioMix: mix
            ))
        }
        #expect(try await inspect(dest).audioTracks == 1)
        // The second track takes over at 1.0 s, or at 0.5 s once 0.5–1.0 s is cut.
        let handover = composited ? 0.5 : 1.0
        let first = try await rms(of: dest, from: 0.1, to: handover - 0.1)
        let second = try await rms(of: dest, from: handover + 0.1, to: handover + 0.9)
        #expect(first > 0.2, "\(first)")
        #expect(second < 0.005, "\(second)")
    }

    @Test("Volume scales a track's level", arguments: [1, 2])
    func attenuatedTrack(audioTracks: Int) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: audioTracks, durationSeconds: 1,
            audio: { track, time in track == 0 ? Self.tone(track, time) : 0 }
        )
        let full = temporaryURL(), quiet = temporaryURL()
        defer { [source, full, quiet].forEach { try? FileManager.default.removeItem(at: $0) } }

        for (dest, volume) in [(full, 1.0), (quiet, 0.25)] {
            _ = try await VideoExporter.export(source: source, options: ExportOptions(
                format: .mp4, quality: .maximum, destination: dest,
                audioMix: [AudioTrackMix(id: 0, label: "Audio", volume: volume)]
            ))
        }
        let ratio = try await rms(of: quiet, from: 0.2, to: 0.8) / rms(of: full, from: 0.2, to: 0.8)
        #expect(abs(ratio - 0.25) < 0.03, "\(ratio)")
    }

    @Test("Muting everything exports no audio track", arguments: [1, 2], [false, true])
    func everythingMuted(audioTracks: Int, composited: Bool) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: audioTracks, durationSeconds: 2, audio: Self.tone
        )
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }
        let mix = (0..<audioTracks).map { AudioTrackMix(id: $0, label: "", isMuted: true) }

        if composited {
            _ = try await CompositorExporter.export(
                source: source, project: project(source: source), cursorTimeline: nil,
                zoomInterpolator: nil, destination: dest, quality: .maximum, audioMix: mix
            )
        } else {
            _ = try await VideoExporter.export(source: source, options: ExportOptions(
                format: .mp4, quality: .maximum, destination: dest, audioMix: mix
            ))
        }
        let media = try await inspect(dest)
        #expect(media.videoTracks == 1)
        #expect(media.audioTracks == 0)
    }

    @Test("A cut that removes all of the audio still exports")
    func cutAvoidsAudio() async throws {
        let source = try await DualAudioFixture.make(
            durationSeconds: 2, audioRange: 0...0.5, audio: Self.tone
        )
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CutExporter.exportMP4(
            source: source, trimRegions: [TrimRegion(startTime: 0, endTime: 1)],
            quality: .maximum, destination: dest
        )
        let media = try await inspect(dest)
        #expect(media.audioTracks == 0)
        #expect(abs(media.duration - 1) < 0.05)
    }

    @Test("Volumes follow the source track when an earlier one is cut away")
    func mixAfterRemovedTrack() async throws {
        // Track 0 only covers the part that is cut, leaving source track 1 alone.
        let source = try await DualAudioFixture.make(
            durationSeconds: 2, audioRanges: [0...0.5, 0...2], audio: Self.tone
        )
        let full = temporaryURL(), quiet = temporaryURL()
        defer { [source, full, quiet].forEach { try? FileManager.default.removeItem(at: $0) } }
        let cut = [TrimRegion(startTime: 0, endTime: 1)]

        let built = try await CompositionTimeline.buildComposition(
            from: AVURLAsset(url: source), keptRanges: [.init(start: 1, end: 2)]
        )
        #expect(built.audioTracks.map(\.sourceIndex) == [1])
        #expect(try await built.composition.loadTracks(withMediaType: .audio).count == 1)

        for (dest, volume) in [(full, 1.0), (quiet, 0.25)] {
            _ = try await CutExporter.exportMP4(
                source: source, trimRegions: cut, quality: .maximum,
                audioMix: [
                    AudioTrackMix(id: 0, label: "System Audio", isMuted: true),
                    AudioTrackMix(id: 1, label: "Microphone", volume: volume),
                ],
                destination: dest
            )
        }
        let ratio = try await rms(of: quiet, from: 0.2, to: 0.8) / rms(of: full, from: 0.2, to: 0.8)
        #expect(abs(ratio - 0.25) < 0.03, "\(ratio)")
    }

    private func rms(of url: URL, from start: Double, to end: Double) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 48_000),
            end: CMTime(seconds: end, preferredTimescale: 48_000)
        )
        #expect(reader.startReading())
        var sum = 0.0
        var count = 0
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            for sample in try block.dataBytes().withUnsafeBytes({ Array($0.bindMemory(to: Float.self)) }) {
                sum += Double(sample * sample)
                count += 1
            }
        }
        try #require(count > 0)
        return (sum / Double(count)).squareRoot()
    }

    // MARK: - Cuts without compositing

    @Test("A dual-audio cut exports to HEVC with one mixed track")
    func cutToHEVC() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 2, color: Self.redGreenBlue)
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CutExporter.exportMP4(
            source: source, trimRegions: Self.cut, quality: .maximum, codec: .hevc, destination: dest
        )
        let media = try await inspect(dest)
        #expect(media.codec == kCMVideoCodecType_HEVC)
        #expect(media.audioTracks == 1)
        #expect(abs(media.duration - 1.5) < 0.05)
        expectRed(try await color(of: dest, at: 14.0 / 30))
        expectBlue(try await color(of: dest, at: 0.5))
    }

    @Test("A cut inside a static stretch doesn't leave the removed frame on screen")
    func sparseFramesAcrossCut() async throws {
        // Nothing is written between 1.0s and 2.5s, so the frame after the cut
        // has to come from 1.0s, which lies inside the removed part.
        let source = try await DualAudioFixture.make(
            durationSeconds: 3, frameTimes: [0, 0.5, 1.0, 2.5], color: Self.redGreenBlue
        )
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CutExporter.exportMP4(
            source: source, trimRegions: [TrimRegion(startTime: 0.4, endTime: 1.5)],
            quality: .maximum, destination: dest
        )
        expectRed(try await color(of: dest, at: 0.3))
        expectBlue(try await color(of: dest, at: 0.45))
        #expect(abs(try await inspect(dest).duration - 1.9) < 0.05)
    }

    @Test("Trimming everything fails instead of writing an empty file")
    func everythingTrimmed() async throws {
        let source = try await DualAudioFixture.make()
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        await #expect(throws: ExportError.self) {
            try await CutExporter.exportMP4(
                source: source, trimRegions: [TrimRegion(startTime: 0, endTime: 5)],
                quality: .maximum, destination: dest
            )
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    // MARK: - Codec and passthrough

    @Test("Requesting HEVC re-encodes an H.264 source", arguments: [1, 2])
    func hevcNeverPassesThrough(audioTracks: Int) async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: audioTracks)
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await MP4Exporter.export(
            source: source, quality: .maximum, codec: .hevc, destination: dest, progress: nil, status: nil
        )
        let media = try await inspect(dest)
        #expect(media.codec == kCMVideoCodecType_HEVC)
        #expect(media.audioTracks == 1)
    }

    @Test("A time range survives passthrough and encoding", arguments: [
        (1, VideoCodec.h264), (2, .h264), (2, .hevc),
    ])
    func timeRange(audioTracks: Int, codec: VideoCodec) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: audioTracks, durationSeconds: 2, color: Self.redGreenBlue
        )
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        let range = CMTimeRange(
            start: CMTime(value: 720, timescale: 600), duration: CMTime(value: 300, timescale: 600)
        )
        _ = try await VideoExporter.export(source: source, options: ExportOptions(
            format: .mp4, quality: .maximum, codec: codec, destination: dest, timeRange: range
        ))
        let media = try await inspect(dest)
        #expect(abs(media.duration - 0.5) < 0.05)
        #expect(media.audioTracks == 1)
        expectBlue(try await color(of: dest, at: 0))
        expectBlue(try await color(of: dest, at: 0.4))
    }

    @Test("A rotated source keeps its orientation when scaled")
    func rotatedSource() async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, width: 1600, height: 800,
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 800, ty: 0)
        ) { _ in (0, 0, 1) }
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await MP4Exporter.export(
            source: source, quality: .web, destination: dest, progress: nil, status: nil
        )
        let video = try await SourceVideo.load(from: AVURLAsset(url: dest))
        #expect(video.naturalSize == CGSize(width: 720, height: 360))
        #expect(CGRect(origin: .zero, size: video.naturalSize).applying(video.preferredTransform)
            == CGRect(x: 0, y: 0, width: 360, height: 720))
        expectBlue(try await color(of: dest, at: 0.2))
    }

    @Test("Recovered recordings remain editable without frame reordering", arguments: VideoCodec.allCases)
    func recoveryTranscode(codec: VideoCodec) async throws {
        // Force a transcode by changing either codec or dimensions.
        let scale = codec == .h264
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: scale ? 1440 : 320, height: scale ? 810 : 180,
            maxKeyFrameInterval: 1, color: { t in (t / 2, 0.2, 1 - t / 2) }
        )
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }
        let options = ExportOptions(
            format: .mp4, quality: scale ? .web : .maximum, codec: codec, destination: dest
        )
        _ = try await VideoExporter.export(source: source, options: options, forRecovery: true)
        let media = try await inspect(dest)
        #expect(media.codec == (scale ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC))
        #expect(media.displaySize == (scale ? CGSize(width: 1280, height: 720) : CGSize(width: 320, height: 180)))
        let tracks = try await AVURLAsset(url: dest).loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let reordered = try await track.load(.requiresFrameReordering)
        #expect(!reordered)
    }

    // MARK: - GIF

    @Test("A composited, cut GIF renders in one pass")
    func compositedGIF() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 2, color: Self.redGreenBlue)
        let dest = temporaryURL("gif")
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CompositorExporter.exportGIF(
            source: source, project: project(source: source), cursorTimeline: nil,
            zoomInterpolator: nil, destination: dest, quality: .maximum
        )
        let gif = try #require(CGImageSourceCreateWithURL(dest as CFURL, nil))
        let count = CGImageSourceGetCount(gif)
        #expect(count > 10)
        let total = try totalDelay(of: gif)
        #expect(abs(total - 1.5) < 0.05, "\(total)")

        let first = try #require(CGImageSourceCreateImageAtIndex(gif, 0, nil))
        let last = try #require(CGImageSourceCreateImageAtIndex(gif, count - 1, nil))
        #expect(CGSize(width: first.width, height: first.height) == CGSize(width: 200, height: 160))
        expectRed(try centerColor(first))
        expectBlue(try centerColor(last))
    }

    @Test("A cut-only GIF drops the removed part")
    func cutGIF() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 2, color: Self.redGreenBlue)
        let dest = temporaryURL("gif")
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CutExporter.exportGIF(
            source: source, trimRegions: Self.cut, quality: .maximum, destination: dest
        )
        let gif = try #require(CGImageSourceCreateWithURL(dest as CFURL, nil))
        let total = try totalDelay(of: gif)
        #expect(abs(total - 1.5) < 0.05, "\(total)")
        for index in 0..<CGImageSourceGetCount(gif) {
            let c = try centerColor(try #require(CGImageSourceCreateImageAtIndex(gif, index, nil)))
            #expect(c[1] < 70, "frame \(index) shows the removed green part: \(c)")
        }
    }

    @Test("GIF delay rounding doesn't add up over a longer recording", arguments: ExportQuality.allCases)
    func longGIFDuration(quality: ExportQuality) async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 6)
        let dest = temporaryURL("gif")
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        _ = try await CutExporter.exportGIF(
            source: source, trimRegions: [TrimRegion(startTime: 2, endTime: 3)],
            quality: quality, destination: dest
        )
        let gif = try #require(CGImageSourceCreateWithURL(dest as CFURL, nil))
        let total = try totalDelay(of: gif)
        #expect(abs(total - 5) <= 0.021, "\(total)")
    }

    private func totalDelay(of gif: CGImageSource) throws -> Double {
        try (0..<CGImageSourceGetCount(gif)).reduce(0) { total, index in
            let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
            let info = try #require(properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            return total + (info[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0)
        }
    }

    // MARK: - Progress and cancellation

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func add(_ value: Double) { lock.withLock { values.append(value) } }
        var all: [Double] { lock.withLock { values } }
    }

    /// Simulate a synchronous read that won't return just because the Swift task was cancelled.
    private final class HeldVideoOutput: AVAssetReaderTrackOutput {
        var entered = DispatchSemaphore(value: 0)
        var release = DispatchSemaphore(value: 0)

        override func copyNextSampleBuffer() -> CMSampleBuffer? {
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
            return nil
        }
    }

    private final class SignallingAudioOutput: AVAssetReaderTrackOutput {
        var entered = DispatchSemaphore(value: 0)

        override func copyNextSampleBuffer() -> CMSampleBuffer? {
            entered.signal()
            return super.copyNextSampleBuffer()
        }
    }

    private func signalled(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 2) == .success)
            }
        }
    }

    @Test("Cancelling a GIF retires a blocked read without waiting or publishing partial output")
    func cancelBlockedGIFRead() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 0)
        let folder = temporaryURL("dir")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { [source, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let original = try Data(contentsOf: source)
        let dest = folder.appendingPathComponent("movie.gif")
        try Data("existing".utf8).write(to: dest)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        let task = Task.detached {
            defer { completed.signal() }
            try await ExportStaging.write(to: dest) { url in
                let asset = AVURLAsset(url: source)
                let video = try await SourceVideo.load(from: asset)
                let reader = try AVAssetReader(asset: asset)
                let output = HeldVideoOutput(track: video.track, outputSettings: nil)
                output.entered = entered
                output.release = release
                reader.add(output)
                try await GIFExporter.writeFrames(
                    from: reader, output: output, timing: nil, totalSeconds: 0.5,
                    budget: .init(duration: 0.5, fps: 25, joins: 0), maxWidth: 160,
                    destination: url, onProgress: { _ in }
                )
            }
        }
        let started = await signalled(entered)
        task.cancel()
        let finished = await signalled(completed)
        defer { release.signal() }
        #expect(started)
        #expect(finished)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["movie.gif"])
        #expect(try Data(contentsOf: dest) == Data("existing".utf8))
        #expect(try Data(contentsOf: source) == original)
        guard finished else { return }
        do {
            try await task.value
            Issue.record("Expected cancellation")
        } catch ExportError.cancelled {}
    }

    @Test("A blocked video read cannot prevent audio delivery or cancellation", arguments: [false, true])
    func cancelBlockedRead(withAudio: Bool) async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: withAudio ? 1 : 0)
        let folder = temporaryURL("dir")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { [source, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let original = try Data(contentsOf: source)
        let dest = folder.appendingPathComponent("movie.mp4")
        try Data("existing".utf8).write(to: dest)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let audioEntered = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        let task = Task.detached {
            defer { completed.signal() }
            try await ExportStaging.write(to: dest) { url in
                let asset = AVURLAsset(url: source)
                let video = try await SourceVideo.load(from: asset)
                let reader = try AVAssetReader(asset: asset)
                let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
                let output = HeldVideoOutput(track: video.track, outputSettings: nil)
                output.entered = entered
                output.release = release
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                              sourceFormatHint: video.formatDescription)
                reader.add(output)
                writer.add(input)
                var lanes: [TranscodeJob.Lane] = [(output, input)]
                if withAudio {
                    let tracks = try await asset.loadTracks(withMediaType: .audio)
                    let track = try #require(tracks.first)
                    let audio = SignallingAudioOutput(track: track, outputSettings: nil)
                    audio.entered = audioEntered
                    let descriptions = try await track.load(.formatDescriptions)
                    let sink = AVAssetWriterInput(mediaType: .audio, outputSettings: nil,
                                                  sourceFormatHint: descriptions.first)
                    reader.add(audio)
                    writer.add(sink)
                    lanes.append((audio, sink))
                }
                let job = TranscodeJob(reader: reader, writer: writer, lanes: lanes,
                    sessionRange: CMTimeRange(start: .zero, duration: try await asset.load(.duration)),
                    audioGain: nil, timing: nil, fades: nil)
                try await job.run { _ in }
            }
        }
        let started = await signalled(entered)
        if withAudio {
            let advanced = await signalled(audioEntered)
            #expect(advanced)
        }
        task.cancel()
        let finished = await signalled(completed)
        release.signal()
        #expect(started)
        #expect(finished)
        do {
            try await task.value
            Issue.record("Expected cancellation")
        } catch ExportError.cancelled {}
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["movie.mp4"])
        #expect(try Data(contentsOf: dest) == Data("existing".utf8))
        #expect(try Data(contentsOf: source) == original)
    }

    @Test("Progress advances while encoding")
    func progressAdvances() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 2)
        let dest = temporaryURL()
        defer { [source, dest].forEach { try? FileManager.default.removeItem(at: $0) } }

        let recorder = Recorder()
        _ = try await CutExporter.exportMP4(
            source: source, trimRegions: Self.cut, quality: .maximum, destination: dest,
            progress: { recorder.add($0) }
        )
        let values = recorder.all
        #expect(values.count > 5)
        #expect(values == values.sorted())
        #expect(values.last == 1)
    }

    @Test(
        "Cancelling leaves the destination as it was and no partial files",
        arguments: [ExportFormat.mp4, .gif], [nil, "original"]
    )
    func cancellation(format: ExportFormat, existing: String?) async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 20)
        let folder = temporaryURL("dir")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent("export.\(format.rawValue)")
        defer { [source, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        try existing?.write(to: dest, atomically: true, encoding: .utf8)

        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let project = project(source: source, duration: 20)
        let task = Task {
            let progress: @Sendable (Double) -> Void = { _ in signal.yield() }
            switch format {
            case .mp4:
                return try await CompositorExporter.export(
                    source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                    destination: dest, quality: .maximum, progress: progress
                )
            case .gif:
                return try await CompositorExporter.exportGIF(
                    source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                    destination: dest, quality: .maximum, progress: progress
                )
            }
        }
        for await _ in started { break }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Export finished despite being cancelled")
        } catch ExportError.cancelled {
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files == (existing == nil ? [] : [dest.lastPathComponent]), "\(files)")
        if let existing {
            #expect(try String(contentsOf: dest, encoding: .utf8) == existing)
        }
    }

    @Test("A finished export replaces an existing file", arguments: [ExportFormat.mp4, .gif])
    func replacesExisting(format: ExportFormat) async throws {
        let source = try await DualAudioFixture.make()
        let folder = temporaryURL("dir")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent("export.\(format.rawValue)")
        defer { [source, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        try "original".write(to: dest, atomically: true, encoding: .utf8)

        _ = try await VideoExporter.export(
            source: source, options: ExportOptions(format: format, quality: .maximum, destination: dest)
        )
        #expect(try Data(contentsOf: dest) != Data("original".utf8))
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files == [dest.lastPathComponent], "\(files)")
    }
}
