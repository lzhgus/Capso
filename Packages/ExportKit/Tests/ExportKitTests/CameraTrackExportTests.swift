import AVFoundation
import CoreImage
import EffectsKit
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
                destination: destination, quality: .maximum
            )
        case .gif:
            return try await CompositorExporter.exportGIF(
                source: project.sourceVideoURL, project: project, cursorTimeline: nil, zoomInterpolator: nil,
                destination: destination, quality: .maximum
            )
        case .m4a:
            preconditionFailure("Expected video format")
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
        for (time, isExpected) in [(0.1, isRed), (0.4, isRed), (0.6, isBlue), (1.2, isBlue)] {
            let colors = try await colors(in: result, at: time)
            #expect(isExpected(colors.camera), "\(time) \(colors)")
            #expect(isGreen(colors.screen), "\(time) \(colors)")
        }
    }

    @Test("Fork export pipeline preserves camera, captions, and keystrokes", arguments: [ExportFormat.mp4, .gif])
    func forkPipelinePreservesNewOverlays(format: ExportFormat) async throws {
        let (screen, camera) = try await makeSources { _ in (1, 0, 0) }
        defer { [screen, camera].forEach { try? FileManager.default.removeItem(at: $0) } }

        var proj = project(source: screen, camera: camera, style: Self.style)
        // Force the fork export pipeline via a crop rect.
        proj.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)

        let captions = CaptionTimeline(cues: [CaptionCue(startTime: 0, endTime: 2, text: "VISIBLE CAPTION")])
        let captionStyle = CaptionStyle(enabled: true, position: .top)
        let keystrokes = KeystrokeTimeline(events: [
            KeystrokeEvent(timestamp: 0.1, label: "⌘C", isCommand: true),
        ])
        let keystrokeStyle = KeystrokeOverlayStyle(
            enabled: true,
            position: .bottomLeft,
            size: .large,
            appearance: .light
        )

        let dest = temporaryURL(format.rawValue)
        defer { try? FileManager.default.removeItem(at: dest) }
        let exported: URL
        switch format {
        case .mp4:
            exported = try await CompositorExporter.export(
                source: screen,
                project: proj,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                keystrokeTimeline: keystrokes,
                keystrokeOverlay: keystrokeStyle,
                captionTimeline: captions,
                captionStyle: captionStyle,
                destination: dest,
                quality: .maximum
            )
        case .gif:
            exported = try await CompositorExporter.exportGIF(
                source: screen,
                project: proj,
                cursorTimeline: nil,
                zoomInterpolator: nil,
                keystrokeTimeline: keystrokes,
                keystrokeOverlay: keystrokeStyle,
                captionTimeline: captions,
                captionStyle: captionStyle,
                destination: dest,
                quality: .maximum
            )
        case .m4a:
            preconditionFailure("Expected video format")
        }

        let frame = try await image(in: exported, at: 0.4)
        let frameSize = CGSize(width: frame.width, height: frame.height)
        let overlayRect = CameraOverlayLayout.compute(
            canvasSize: frameSize, cameraAspect: 4.0 / 3.0, style: Self.style, zoomScale: 1
        ).rect
        let camColor = try color(of: frame, x: overlayRect.midX, y: overlayRect.midY)
        #expect(isRed(camColor), "Expected red camera PiP in fork \(format) export, got \(camColor)")

        // Sample a baseline without captions/keystrokes to confirm both text overlays drew non-green pixels.
        var baselineProj = proj
        baselineProj.cameraOverlay.enabled = false
        let baselineDest = temporaryURL(format.rawValue)
        defer { try? FileManager.default.removeItem(at: baselineDest) }
        let baselineURL = try await export(baselineProj, as: format)
        defer { try? FileManager.default.removeItem(at: baselineURL) }
        let baselineFrame = try await image(in: baselineURL, at: 0.4)

        func changedPixelCount(between a: CGImage, and b: CGImage, xRange: Range<Int>, yRange: Range<Int>) throws -> Int {
            let w = a.width
            let h = a.height
            #expect(b.width == w && b.height == h)
            func rasterize(_ cg: CGImage) throws -> [UInt8] {
                var bytes = [UInt8](repeating: 0, count: w * h * 4)
                let ctx = try #require(CGContext(
                    data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return bytes
            }
            let bytesA = try rasterize(a)
            let bytesB = try rasterize(b)
            var count = 0
            for y in yRange where y >= 0 && y < h {
                for x in xRange where x >= 0 && x < w {
                    let i = (y * w + x) * 4
                    let diff = abs(Int(bytesA[i]) - Int(bytesB[i]))
                        + abs(Int(bytesA[i + 1]) - Int(bytesB[i + 1]))
                        + abs(Int(bytesA[i + 2]) - Int(bytesB[i + 2]))
                    if diff > 40 {
                        count += 1
                    }
                }
            }
            return count
        }

        // Top band (caption at .top) and bottom-left band (keystroke pill at .bottomLeft, separate from bottom-right camera).
        let topChanged = try changedPixelCount(
            between: frame, and: baselineFrame, xRange: 0..<frame.width, yRange: 0..<(frame.height / 3)
        )
        #expect(topChanged > 50, "Expected caption banner in top band of fork \(format) export, got \(topChanged) changed pixels")

        let bottomLeftChanged = try changedPixelCount(
            between: frame, and: baselineFrame, xRange: 0..<(frame.width / 2), yRange: (frame.height * 2 / 3)..<frame.height
        )
        #expect(bottomLeftChanged > 50, "Expected keystroke pill in bottom-left band of fork \(format) export, got \(bottomLeftChanged) changed pixels")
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

    @Test("Camera overlay animates between sparse screen frames on normal-speed MP4 export")
    func cameraAnimatesOnSparseScreenRecording() async throws {
        // Screen recording only emits frames at t=0 and t=1.9s (idle screen), while the
        // camera switches from red to blue at t=1.0s.
        let screen = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 320, height: 240, frameTimes: [0, 1.9]
        ) { _ in (0, 1, 0) }
        let camera = try await DualAudioFixture.make(
            audioTrackCount: 0, durationSeconds: 2, width: 160, height: 120
        ) { $0 < 1 ? (1, 0, 0) : (0, 0, 1) }
        defer { [screen, camera].forEach { try? FileManager.default.removeItem(at: $0) } }

        let result = try await export(project(source: screen, camera: camera), as: .mp4)
        defer { try? FileManager.default.removeItem(at: result) }

        let early = try await colors(in: result, at: 0.4).camera
        let middle = try await colors(in: result, at: 1.3).camera
        #expect(isRed(early), "Expected red camera at 0.4s, got \(early)")
        #expect(isBlue(middle), "Expected blue camera at 1.3s between sparse screen frames, got \(middle)")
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
