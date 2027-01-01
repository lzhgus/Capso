import AVFoundation
import CoreImage
import Foundation
import ImageIO
import SharedKit
import Testing

@testable import EditorKit
@testable import ExportKit

@Suite("Camera track export", .serialized)
struct CameraTrackExportTests {
    private static let size = CGSize(width: 320, height: 240)
    private static let style = CameraOverlayStyle(shape: .square, sizeFraction: 0.4, shadowEnabled: false)

    private func temporaryURL(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-camera-export-\(UUID().uuidString).\(ext)")
    }

    private func project(
        source: URL, camera: URL, style: CameraOverlayStyle = style, trims: [TrimRegion] = []
    ) -> RecordingProject {
        RecordingProject(
            sourceVideoURL: source, cameraVideoURL: camera, showsCursor: false, videoDuration: 2,
            videoSize: Self.size, recordingAreaSize: Self.size, trimRegions: trims,
            backgroundStyle: BackgroundStyle(enabled: false), cameraOverlay: style
        )
    }

    private func export(_ project: RecordingProject, as format: ExportFormat) async throws -> URL {
        let destination = temporaryURL(format.rawValue)
        switch format {
        case .mp4:
            return try await CompositorExporter.export(
                source: project.sourceVideoURL, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                blurEffects: project.effectSegments.filter { $0.kind == .blur }, destination: destination, quality: .maximum
            )
        case .gif:
            return try await CompositorExporter.exportGIF(
                source: project.sourceVideoURL, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                blurEffects: project.effectSegments.filter { $0.kind == .blur }, destination: destination, quality: .maximum
            )
        }
    }

    private func duration(of url: URL) async throws -> Double {
        guard url.pathExtension == "gif" else { return try await AVURLAsset(url: url).load(.duration).seconds }
        let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try (0..<CGImageSourceGetCount(gif)).reduce(0) { try $0 + delay(of: $1, in: gif) }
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

    /// Colours at the centre of the camera overlay and at the top left, away from it.
    private func colors(in url: URL, at time: Double) async throws -> (camera: [Int], screen: [Int]) {
        let image = try await image(in: url, at: time)
        #expect(CGSize(width: image.width, height: image.height) == Self.size)
        let overlay = CameraOverlayLayout.compute(
            canvasSize: Self.size, cameraAspect: 4.0 / 3.0, style: Self.style, zoomScale: 1
        ).rect
        return (
            try color(of: image, x: overlay.midX, y: overlay.midY),
            try color(of: image, x: 20, y: Self.size.height - 20)
        )
    }

    private func color(of image: CGImage, x: CGFloat, y: CGFloat) throws -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: -x, y: -y, width: CGFloat(image.width), height: CGFloat(image.height)))
        return pixel.prefix(3).map(Int.init)
    }

    private func isRed(_ c: [Int]) -> Bool { c[0] > 190 && c[1] < 80 && c[2] < 80 }
    private func isGreen(_ c: [Int]) -> Bool { c[1] > 190 && c[0] < 80 && c[2] < 80 }
    private func isBlue(_ c: [Int]) -> Bool { c[2] > 190 && c[0] < 80 && c[1] < 80 }

    private func makeSources(
        cameraDuration: Double = 2, camera: @escaping (Double) -> (r: Double, g: Double, b: Double)
    ) async throws -> (screen: URL, camera: URL) {
        (
            try await DualAudioFixture.make(
                audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240
            ) { _ in (0, 1, 0) },
            try await DualAudioFixture.make(
                audioTrackCount: 0, durationSeconds: cameraDuration, width: 320, height: 240, color: camera
            )
        )
    }

    enum Join: CaseIterable { case middle, head, multiple, speed, lastHold, start, end, fractional, rounded, continuous, shortTail }

    @Test("A cut presents the correct mask from the first displayed frame",
          arguments: Join.allCases, [ExportFormat.mp4, .gif])
    func heldCut(join: Join, format: ExportFormat) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 12, width: 320, height: 240,
            frameTimes: join == .continuous ? (0..<720).map { Double($0) / 60 }
                : join == .lastHold ? [0, 0.033, 0.062] : [0, 0.033, 0.062, 11.967], centerStripe: true
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let cut: Double = switch join {
        case .continuous, .shortTail: 2.01
        case .head: 0
        case .fractional: 2.06
        default: 2
        }
        let resume = join == .shortTail ? 11.99 : join == .rounded ? 5.1013 : 5
        var trims = [TrimRegion(startTime: cut, endTime: resume)]
        if join == .multiple {
            trims += [TrimRegion(startTime: 6, endTime: 8), TrimRegion(startTime: 9, endTime: 10)]
        }
        var project = RecordingProject(
            sourceVideoURL: source, showsCursor: false, videoDuration: 12, videoSize: Self.size,
            recordingAreaSize: Self.size, trimRegions: trims, backgroundStyle: BackgroundStyle(enabled: false)
        )
        project.effectSegments = [.init(startTime: join == .continuous ? 5.006
                                            : join == .start || join == .rounded ? resume : 3,
                                        endTime: join == .end ? 5 : join == .multiple ? 7 : 12,
                                        payload: .blur(.init()))]
        if join == .multiple {
            project.effectSegments.append(.init(startTime: 9.5, endTime: 12, payload: .blur(.init())))
        }
        if join == .speed {
            project.effectSegments.append(.init(startTime: 0, endTime: 12, payload: .speed(.init(rate: 2))))
        }
        let output = try await export(project, as: format)
        defer { try? FileManager.default.removeItem(at: output) }
        let boundary = join == .speed ? cut / 2 : cut
        // Inspect the held image too. Looking only at PTS >= boundary can miss seconds of exposure.
        var frames: [(pts: Double, center: Int)] = []
        if format == .gif {
            let gif = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
            var pts = 0.0
            for index in 0..<CGImageSourceGetCount(gif) {
                let frame = try #require(CGImageSourceCreateImageAtIndex(gif, index, nil))
                frames.append((pts, try color(of: frame, x: 160, y: 120)[0]))
                pts += try delay(of: index, in: gif)
            }
        } else {
            let asset = AVURLAsset(url: output)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: asset)
            let video = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            reader.add(video)
            try #require(reader.startReading())
            while let sample = video.copyNextSampleBuffer() {
                let buffer = try #require(sample.imageBuffer)
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                let bytes = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
                frames.append((sample.presentationTimeStamp.seconds, Int(bytes[120 * CVPixelBufferGetBytesPerRow(buffer) + 160 * 4])))
            }
            #expect(reader.status == .completed)
        }
        try #require(!frames.isEmpty)
        let length = try await duration(of: output)
        #expect(abs(length - (join == .speed ? 4.5 : join == .multiple ? 6 : 12 - resume + cut)) < 0.05)
        if join == .continuous || join == .shortTail {
            // The edit can round down by one 600 Hz unit. Check the actual image on screen.
            let displayed = try #require(frames.last { $0.pts <= boundary + 0.0001 })
            #expect(displayed.center < 180)
        }
        for (i, frame) in frames.enumerated() {
            let end = i + 1 < frames.count ? frames[i + 1].pts : length
            let middle = (frame.pts + end) / 2
            // A mask includes its end instant. The next sample must clear it.
            let masked = (join == .end && abs(frame.pts - boundary) < 0.0001)
                || (middle >= boundary && join != .end && !(join == .multiple && (3..<4).contains(middle)))
            if masked {
                #expect(frame.center < 180, "Clear from \(frame.pts) to \(end)")
            } else {
                #expect(frame.center > 220, "Unexpected mask at \(frame.pts)")
            }
            if join != .end && frame.pts < boundary - 0.0001 && end > boundary + 0.0001 {
                #expect(frame.center < 180, "Held clear frame across \(boundary) until \(end)")
            }
        }
    }

    enum Edit: CaseIterable { case none, nextSampleInsideBlur, cut, doubleSpeed }

    @Test("Blur starts and clears on a held screen without cursor or zoom",
          arguments: Edit.allCases, [ExportFormat.mp4, .gif])
    func sparseBlur(edit: Edit, format: ExportFormat) async throws {
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 10, width: 320, height: 240,
            frameTimes: edit == .nextSampleInsideBlur ? [0, 6, 9.967] : [0, 9.967], centerStripe: true
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let cuts = edit == .cut ? [TrimRegion(startTime: 1, endTime: 2)] : []
        var project = RecordingProject(
            sourceVideoURL: source, showsCursor: false, videoDuration: 10,
            videoSize: Self.size, recordingAreaSize: Self.size, trimRegions: cuts,
            backgroundStyle: BackgroundStyle(enabled: false)
        )
        project.effectSegments = [.init(startTime: 3, endTime: 8, payload: .blur(.init()))]
        if edit == .doubleSpeed {
            // Keep the screen static. An animated speed label requires fixed-rate output.
            project.effectSegments.append(.init(startTime: 0, endTime: 10, payload: .speed(.init(rate: 2, showLabel: false))))
        }
        let output = try await export(project, as: format)
        defer { try? FileManager.default.removeItem(at: output) }
        // The two edges need frames. A stationary mask needs no repeated writes.
        if format == .gif {
            let gif = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
            #expect(CGImageSourceGetCount(gif) < 15)
        } else {
            let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
            let cursor = try #require(track.makeSampleCursorAtFirstSampleInDecodeOrder())
            #expect(cursor.stepInDecodeOrder(byCount: 15) < 14)
        }

        // A white stripe on black crosses the mask. Check both sides of each boundary
        // and a point on the same stripe outside the mask, in source coordinates.
        for time in [2.6, 3.4, 5.5, 7.6, 8.4] {
            let pts = edit == .cut ? time - 1 : edit == .doubleSpeed ? time / 2 : time
            let frame = try await image(in: output, at: pts)
            let center = try color(of: frame, x: 160, y: 120)[0]
            let outside = try color(of: frame, x: 160, y: 20)[0]
            #expect(outside > 220)
            if (3...8).contains(time) {
                #expect(center < 180, "Clear at source time \(time): \(center)")
            } else {
                #expect(center > 220, "Blurred at source time \(time): \(center)")
            }
        }
    }

    @Test("The camera keeps playing on a held screen", arguments: [ExportFormat.mp4, .gif])
    func sparseCamera(format: ExportFormat) async throws {
        let screen = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240, frameTimes: [0, 1.967]
        ) { _ in (0, 1, 0) }
        defer { try? FileManager.default.removeItem(at: screen) }
        let camera = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240
        ) { $0 < 1 ? (1, 0, 0) : (0, 0, 1) }
        defer { try? FileManager.default.removeItem(at: camera) }
        let output = try await export(project(source: screen, camera: camera), as: format)
        defer { try? FileManager.default.removeItem(at: output) }
        let first = try await colors(in: output, at: 0.5)
        let second = try await colors(in: output, at: 1.5)
        #expect(isGreen(first.screen) && isGreen(second.screen))
        #expect(isRed(first.camera))
        #expect(isBlue(second.camera))
    }

    @Test("The camera appears in its corner, unless it's hidden", arguments: [ExportFormat.mp4, .gif])
    func cameraVisibility(format: ExportFormat) async throws {
        let (screen, camera) = try await makeSources { _ in (1, 0, 0) }
        defer { [screen, camera].forEach { try? FileManager.default.removeItem(at: $0) } }

        for enabled in [true, false] {
            var style = Self.style
            style.enabled = enabled
            let result = try await export(project(source: screen, camera: camera, style: style), as: format)
            defer { try? FileManager.default.removeItem(at: result) }
            for time in [0, 1, 1.9] {
                let colors = try await colors(in: result, at: time)
                #expect(enabled ? isRed(colors.camera) : isGreen(colors.camera), "\(time) \(colors)")
                #expect(isGreen(colors.screen), "\(time) \(colors)")
            }
        }
    }

    @Test("The camera stays in sync across a cut", arguments: [ExportFormat.mp4, .gif])
    func cut(format: ExportFormat) async throws {
        // Green would blend in with the screen; it only covers the part that is cut.
        let (screen, camera) = try await makeSources { time in
            time < 0.5 ? (1, 0, 0) : time < 1.2 ? (0, 1, 0) : (0, 0, 1)
        }
        defer { [screen, camera].forEach { try? FileManager.default.removeItem(at: $0) } }

        let result = try await export(
            project(source: screen, camera: camera, trims: [TrimRegion(startTime: 0.5, endTime: 1.2)]), as: format
        )
        defer { try? FileManager.default.removeItem(at: result) }
        #expect(abs(try await duration(of: result) - 1.3) < 0.05)
        for (time, isExpected) in [(0.1, isRed), (0.4, isRed), (0.501, isBlue), (0.6, isBlue), (1.2, isBlue)] {
            let colors = try await colors(in: result, at: time)
            #expect(isExpected(colors.camera), "\(time) \(colors)")
            #expect(isGreen(colors.screen), "\(time) \(colors)")
        }
    }

    @Test("A camera video that ends early holds its last frame")
    func shortCamera() async throws {
        let (screen, camera) = try await makeSources(cameraDuration: 1) { $0 < 0.5 ? (1, 0, 0) : (0, 0, 1) }
        defer { [screen, camera].forEach { try? FileManager.default.removeItem(at: $0) } }

        let result = try await export(project(source: screen, camera: camera), as: .mp4)
        defer { try? FileManager.default.removeItem(at: result) }
        #expect(abs(try await duration(of: result) - 2) < 0.05)
        #expect(isBlue(try await colors(in: result, at: 1.9).camera))
    }

    @Test("A camera video that was deleted is left out")
    func missingCamera() async throws {
        let (screen, camera) = try await makeSources { _ in (1, 0, 0) }
        try FileManager.default.removeItem(at: camera)
        defer { try? FileManager.default.removeItem(at: screen) }

        let result = try await export(project(source: screen, camera: camera), as: .mp4)
        defer { try? FileManager.default.removeItem(at: result) }
        #expect(isGreen(try await colors(in: result, at: 1).camera))
    }

    @Test("A damaged camera video is left out instead of failing the export", arguments: [ExportFormat.mp4, .gif])
    func damagedCamera(format: ExportFormat) async throws {
        let (screen, camera) = try await makeSources { _ in (1, 0, 0) }
        try Data("not a movie".utf8).write(to: camera)
        defer { [screen, camera].forEach { try? FileManager.default.removeItem(at: $0) } }

        let result = try await export(project(source: screen, camera: camera), as: format)
        defer { try? FileManager.default.removeItem(at: result) }
        #expect(abs(try await duration(of: result) - 2) < 0.05)
        #expect(isGreen(try await colors(in: result, at: 1).camera))
    }
}

@Suite("CameraFrameSampler", .serialized)
struct CameraFrameSamplerTests {
    private func color(_ image: CIImage?, x: CGFloat = 0.5, y: CGFloat = 0.5) throws -> [UInt8] {
        let image = try #require(image)
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(
            image, toBitmap: &pixel, rowBytes: 4,
            bounds: CGRect(
                x: (image.extent.width * x).rounded(), y: (image.extent.height * y).rounded(), width: 1, height: 1
            ),
            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        )
        return Array(pixel.prefix(3))
    }

    /// Which second of the video a frame is from: red, green, blue, then repeating.
    private func second(_ image: CIImage?) throws -> Int {
        let color = try color(image)
        return (0..<3).max { color[$0] < color[$1] }!
    }

    @Test("Requests in any order get the frame on screen at that time")
    func anyOrder() async throws {
        let url = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 12) { time in
            [(1, 0, 0), (0, 1, 0), (0, 0, 1)][Int(time) % 3]
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let sampler = try await CameraFrameSampler(url: url)

        // In order, slightly out of order, a jump ahead, back to the start, and past the end.
        for time in [0, 0.5, 1.0, 1.1, 1.0667, 2.5, 11.5, 11.4667, 3.5, 0, 0.1, 10.5, 30, 29, 1.5] {
            #expect(try second(sampler.frame(at: time)) == Int(min(time, 11.9)) % 3, "\(time)")
        }
    }

    @Test("A frame held longer than the preroll is found after a jump")
    func sparseFrames() async throws {
        let url = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 14, frameTimes: [0, 1, 13]
        ) { $0 < 1 ? (1, 0, 0) : $0 < 13 ? (0, 1, 0) : (0, 0, 1) }
        defer { try? FileManager.default.removeItem(at: url) }
        let sampler = try await CameraFrameSampler(url: url)
        #expect(try second(sampler.frame(at: 11)) == 1)
        #expect(try second(sampler.frame(at: 12)) == 1)
        #expect(try second(sampler.frame(at: 13.5)) == 2)
        #expect(try second(sampler.frame(at: 0)) == 0)
    }

    @Test("The track's orientation is applied")
    func orientation() async throws {
        let url = try await DualAudioFixture.make(
            audioTrackCount: 0, width: 320, height: 160,
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 160, ty: 0)
        ) { _ in (1, 0, 0) }
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(try await CameraFrameSampler(url: url).frame(at: 0))
        #expect(image.extent == CGRect(x: 0, y: 0, width: 160, height: 320))
        #expect(try second(image) == 0)
    }

    @Test("A file without video is refused")
    func notAVideo() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        try Data("not a movie".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: (any Error).self) { try await CameraFrameSampler(url: url) }
    }
}
