import AVFoundation
import CoreImage
import ImageIO
import Testing
import EditorKit
@testable import ExportKit

struct VideoAnnotationExportTests {
    let size = CGSize(width: 320, height: 240)
    let mark = VideoAnnotation(startTime: 0.5, endTime: 1.5,
                               shape: .box(.init(x: 0.4, y: 0.3, width: 0.2, height: 0.4)))

    @Test func previewAndExportMatch() {
        let marks = [mark, VideoAnnotation(startTime: 0, endTime: 1,
                     shape: .arrow(start: .zero, end: CGPoint(x: 0.4, y: 0.5)))]
        let effects = FrameEffects(sourceSize: size, backgroundStyle: .default, cursorTimeline: nil,
            zoomInterpolator: nil, blurEffects: [], annotations: marks, cursorImage: .init(nil),
            cursorSprites: nil, cursorOverlayProvider: nil, motionBlur: .off, camera: nil, cameraOverlay: .default,
            keystrokeTimeline: nil, keystrokeOverlay: .default, captionTimeline: nil, captionStyle: .default)
        let rect = CGRect(origin: .zero, size: size)
        let frame = CIImage(color: .black).cropped(to: rect)
        let context = CIContext()
        func pixels(_ image: CIImage) -> [UInt8] {
            var data = [UInt8](repeating: 0, count: 320 * 240 * 4)
            context.render(image, toBitmap: &data, rowBytes: 320 * 4, bounds: rect,
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return data
        }
        for time in [0.55, 0.9, 1.4] {
            let preview = FrameCompositor(sourceSize: size, backgroundStyle: .default, outputScale: 1)
                .compose(frame: frame, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil,
                         annotations: marks, time: time)
            let export = effects.render(frame, at: time, sampleTime: time, previousTime: time - 0.03,
                                        targetSize: size, masks: [])
            #expect(pixels(preview) == pixels(export))
            #expect(pixels(export) != pixels(frame))
        }
    }

    @Test func retinaStrokeSurvivesBothEncoders() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 2, width: 320,
            height: 240, frameTimes: [0, 0.03, 1.96]) { _ in (0, 0, 0) }
        defer { try? FileManager.default.removeItem(at: source) }
        var project = RecordingProject(sourceVideoURL: source, videoDuration: 2, videoSize: size,
                                       recordingAreaSize: CGSize(width: 160, height: 120))
        project.annotations = [mark]
        project.annotations[0].color = .white
        let context = CIContext()
        for format in ["mp4", "gif"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(format)")
            defer { try? FileManager.default.removeItem(at: url) }
            let frame: CGImage
            if format == "gif" {
                _ = try await CompositorExporter.exportGIF(source: source, project: project, cursorTimeline: nil,
                    zoomInterpolator: nil, destination: url, quality: .maximum)
                let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
                frame = try #require(CGImageSourceCreateImageAtIndex(gif, CGImageSourceGetCount(gif) / 2, nil))
            } else {
                _ = try await CompositorExporter.export(source: source, project: project, cursorTimeline: nil,
                    zoomInterpolator: nil, destination: url, quality: .maximum)
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                frame = try await generator.image(at: CMTime(value: 1, timescale: 1)).image
            }
            var row = [UInt8](repeating: 0, count: 32 * 4)
            context.render(CIImage(cgImage: frame), toBitmap: &row, rowBytes: 128,
                           bounds: CGRect(x: 112, y: 120, width: 32, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            #expect((0..<32).filter { row[$0 * 4] > 127 }.count == 8)
        }
    }

    @Test func stillMovieShowsFade() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 2, width: 320,
            height: 240, frameTimes: [0, 0.03, 1.96]) { _ in (0, 0, 0) }
        defer { try? FileManager.default.removeItem(at: source) }
        var project = RecordingProject(sourceVideoURL: source, videoDuration: 2, videoSize: size, recordingAreaSize: size)
        project.annotations = [mark]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await CompositorExporter.export(source: source, project: project, cursorTimeline: nil,
            zoomInterpolator: nil, destination: url, quality: .maximum)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var levels = Set<Int>()
        let context = CIContext()
        for tick in 31...39 {
            let image = try await generator.image(at: CMTime(value: Int64(tick), timescale: 60)).image
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(CIImage(cgImage: image), toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: 128, y: 120, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            if pixel[0] > 10 { levels.insert(Int(pixel[0]) / 10) }
        }
        #expect(levels.count >= 3)
    }
}
