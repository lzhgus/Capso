import CoreImage
import Foundation
import Testing
@testable import EditorKit

struct SpeedLabelTests {
    private func oldProject() throws -> RecordingProject {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RecordingProject.self, from: VideoAnnotationTests.original)
    }

    @Test func defaultsAndPlaybackTime() throws {
        var project = try oldProject()
        #expect(project.speedLabels.isEmpty)
        #expect(!SpeedEffectPayload(rate: 1.5).showLabel)
        #expect(!SpeedEffectPayload(rate: 0.5).showLabel)
        #expect(SpeedEffectPayload(rate: 2).showLabel)
        project.effectSegments = [.init(startTime: 1, endTime: 5.8, payload: .speed(.init(rate: 8)))]
        let timeline = project.speedLabels
        #expect(timeline.active(at: 0.9) == nil)
        #expect(timeline.active(at: 1) == nil)
        #expect(timeline.active(at: 3)?.rate == 8)
        #expect(timeline.active(at: 3)?.opacity == 1)
        for t in [1.6, 5.2] {
            let label = try #require(timeline.active(at: t))
            #expect(abs(label.opacity - 0.5) < 0.00001)
        }
        #expect(timeline.active(at: 6) == nil)
        project.effectSegments[0].endTime = 5.799
        #expect(project.speedLabels.isEmpty)
        project.effectSegments[0].endTime = 6
        project.trimRegions = [.init(startTime: 2, endTime: 3)]
        #expect(project.speedLabels.isEmpty)
    }

    @Test func cameraAvoidanceAndMargins() throws {
        let size = CGSize(width: 640, height: 360)
        let rect = CGRect(origin: .zero, size: size)
        let compositor = FrameCompositor(sourceSize: size, backgroundStyle: .default, outputScale: 1)
        let frame = CIImage(color: .white).cropped(to: rect)
        var project = try oldProject()
        project.effectSegments = [.init(startTime: 1, endTime: 6, payload: .speed(.init(rate: 8)))]
        project.cameraOverlay = .init(position: .topRight, shadowEnabled: false)
        let context = CIContext()
        for (camera, ready) in [(false, false), (true, false), (true, true)] {
            project.cameraVideoURL = camera ? URL(fileURLWithPath: "/camera.mov") : nil
            let label = try #require(project.speedLabels.active(at: 3))
            let image = compositor.compose(frame: frame, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil,
                speedLabel: label, cameraFrame: ready ? frame : nil, cameraOverlay: project.cameraOverlay)
            var bytes = [UInt8](repeating: 0, count: 640 * 360 * 4)
            context.render(image, toBitmap: &bytes, rowBytes: 640 * 4, bounds: rect,
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            let dark = (0..<640).filter { bytes[(22 * 640 + $0) * 4] < 125 }
            let first = try #require(dark.first)
            let last = try #require(dark.last)
            #expect(camera ? last < 320 : first > 320)
            #expect(abs((camera ? first : 639 - last) - 13) <= 2)
        }
        project.cameraOverlay.enabled = false
        #expect(project.speedLabels.active(at: 3)?.onLeft == false)
        project.cameraOverlay = .init(position: .bottomRight)
        #expect(project.speedLabels.active(at: 3)?.onLeft == false)
    }

    @Test func oldDecoderIgnoresNewFields() throws {
        struct OldProject: Decodable {
            struct Keys: Decodable {
                let size: KeystrokeOverlaySize
                let appearance: KeystrokeOverlayAppearance
                let position: KeystrokeOverlayPosition
            }
            struct Segment: Decodable {
                struct Effect: Decodable {
                    struct Speed: Decodable {
                        let rate: Double
                        let muteAudio: Bool
                    }
                    let type: RecordingEffectKind
                    let payload: Speed
                }
                let payload: Effect
            }
            let effectSegments: [Segment]
            let keystrokeOverlay: Keys
        }
        var project = try oldProject()
        project.effectSegments[0].payload = .speed(.init(rate: 8, muteAudio: true))
        project.annotations = [.init(startTime: 1, endTime: 3, shape: .box(.centeredRedaction))]
        project.keystrokeOverlay = .newProject
        project.keystrokeOverlay.extraScale = 1.3
        let encoded = try JSONEncoder().encode(project)
        let old = try JSONDecoder().decode(OldProject.self, from: encoded)
        #expect(old.keystrokeOverlay.size == .large)
        #expect(old.effectSegments[0].payload.type == .speed)
        #expect(old.effectSegments[0].payload.payload.rate == 8)
        #expect(old.effectSegments[0].payload.payload.muteAudio)
        #expect(try JSONDecoder().decode(RecordingProject.self, from: encoded) == project)
    }
}
