import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import EditorKit

@Suite("Motion blur")
struct MotionBlurTests {
    private static let frameSize = CGSize(width: 1920, height: 1080)
    private static let active: [MotionBlurLevel] = [.low, .medium, .high]

    private func compute(
        _ previous: FrameTransform, _ current: FrameTransform,
        _ level: MotionBlurLevel = .medium, size: CGSize = frameSize
    ) -> MotionBlurParameters {
        .compute(from: previous, to: current, frameSize: size, level: level)
    }

    private func view(_ scale: Double, _ x: Double = 0.5, _ y: Double = 0.5) -> FrameTransform {
        FrameTransform(scale: scale, translateX: x, translateY: y)
    }

    // MARK: - Model

    @Test("Levels map to their intensity")
    func intensities() {
        #expect(MotionBlurLevel.allCases.map(\.intensity) == [0, 0.5, 1, 2])
    }

    @Test("The level survives a JSON round trip, and older projects default to off")
    func projectCoding() throws {
        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/rec.mov"), videoDuration: 1,
            videoSize: Self.frameSize, recordingAreaSize: Self.frameSize
        )
        #expect(project.motionBlur == .off)
        let original = project
        project.motionBlur = .high
        #expect(project != original)

        let data = try JSONEncoder().encode(project)
        #expect(try JSONDecoder().decode(RecordingProject.self, from: data) == project)

        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json.removeValue(forKey: "motionBlur") as? String == "high")
        let legacy = try JSONDecoder().decode(
            RecordingProject.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(legacy.motionBlur == .off)
    }

    // MARK: - Movement

    @Test("Off, empty frames and still views produce no blur")
    func noBlur() {
        #expect(compute(view(1), view(2, 0.2, 0.8), .off) == .none)
        #expect(compute(view(1), view(2), size: .zero) == .none)
        for level in Self.active {
            #expect(compute(view(2, 0.3, 0.3), view(2, 0.3, 0.3), level).isZero)
        }
    }

    @Test("Entering or leaving a zoom isn't mistaken for a pan")
    func identityIsCentred() {
        for level in Self.active {
            #expect(compute(.identity, view(1), level).isZero)
            #expect(compute(view(1), .identity, level).isZero)
            #expect(compute(.identity, view(1.02), level).panRadius == 0)
        }
    }

    @Test("Zooming in or out only blurs radially, more so at higher levels")
    func pureZoom() {
        for (previous, current) in [(view(1), view(1.05)), (view(1.05), view(1))] {
            let blurs = Self.active.map { compute(previous, current, $0) }
            #expect(blurs.allSatisfy { $0.zoomAmount > 0 && $0.panRadius == 0 && $0.panAngle == 0 })
            #expect(blurs.allSatisfy { $0.zoomCenter == CGPoint(x: 960, y: 540) })
            #expect(blurs[0].zoomAmount < blurs[1].zoomAmount)
            #expect(blurs[1].zoomAmount < blurs[2].zoomAmount)
        }
        #expect(abs(compute(view(1), view(1.05)).zoomAmount - 11) < 1e-9)
    }

    @Test("Panning only blurs along the direction the content moves", arguments: [
        (0.51, 0.5, Double.pi),       // focus right → content left
        (0.49, 0.5, 0),
        (0.5, 0.51, Double.pi / 2),   // focus down → content up, +y in Core Image
        (0.5, 0.49, -Double.pi / 2),
    ])
    func purePan(x: Double, y: Double, angle: Double) {
        let blur = compute(view(2), view(2, x, y))
        #expect(blur.zoomAmount == 0)
        #expect(blur.panRadius > 0)
        #expect(abs(cos(blur.panAngle) - cos(angle)) < 1e-9 && abs(sin(blur.panAngle) - sin(angle)) < 1e-9)
    }

    @Test("Tiny movement is dropped and fast movement is capped")
    func limits() {
        #expect(compute(view(2), view(2.001, 0.5001)).isZero)
        let fast = Self.active.map { compute(view(1), view(4, 0.1, 0.9), $0) }
        #expect(fast.map(\.zoomAmount) == [9, 18, 36])
        #expect(fast.map(\.panRadius) == [7.5, 15, 30])
    }

    /// One 30 fps frame from the middle of a 0.75 s ramp up to `zoomLevel`, where it moves fastest.
    private func fastestStep(to zoomLevel: Double) -> (previous: FrameTransform, current: FrameTransform) {
        let zoom = ZoomInterpolator(
            segments: [ZoomSegment(startTime: 1, endTime: 4, zoomLevel: zoomLevel, focusMode: .manual(x: 0.9, y: 0.1))],
            frameSize: Self.retinaSize
        )
        let middle = 1 + ZoomInterpolator.rampDuration / 2
        return (
            zoom.transform(at: middle - 1.0 / 60, cursorPosition: nil),
            zoom.transform(at: middle + 1.0 / 60, cursorPosition: nil)
        )
    }

    private static let retinaSize = CGSize(width: 3840, height: 2160)

    @Test("Levels stay distinct however fast the view moves", arguments: [3.0, 5.0], [frameSize, retinaSize])
    func levelsNeverMeet(zoomLevel: Double, size: CGSize) {
        let step = fastestStep(to: zoomLevel)
        let steps = [step, (view(zoomLevel, 0.2, 0.2), view(zoomLevel + 2, 0.8, 0.8))]
        for (previous, current) in steps {
            let blurs = Self.active.map { compute(previous, current, $0, size: size) }
            for strengths in [blurs.map(\.zoomAmount), blurs.map(\.panRadius)] {
                #expect(0 < strengths[0] && strengths[0] < strengths[1] && strengths[1] < strengths[2], "\(strengths)")
            }
        }
    }

    // MARK: - Pixels

    /// Grey values of a padded 200×200 frame with 20 px black and white stripes.
    private func render(
        _ blur: MotionBlurParameters, vertical: Bool = true
    ) -> (width: Int, pixels: [UInt8]) {
        let size = CGSize(width: 200, height: 200)
        let extent = CGRect(origin: .zero, size: size)
        var stripes = CIImage(color: .white).cropped(to: extent)
        for offset in stride(from: 0, to: 200, by: 40) {
            let rect = vertical
                ? CGRect(x: offset, y: 0, width: 20, height: 200)
                : CGRect(x: 0, y: offset, width: 200, height: 20)
            stripes = CIImage(color: .black).cropped(to: rect).composited(over: stripes)
        }
        let style = BackgroundStyle(
            enabled: true, colorType: .solid, solidColor: CodableColor(red: 0, green: 0, blue: 1),
            padding: 40, cornerRadius: 0, shadowEnabled: false
        )
        let image = FrameCompositor(sourceSize: size, backgroundStyle: style, outputScale: 1).compose(
            frame: stripes, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil, motionBlur: blur
        )
        let side = Int(image.extent.width)
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        CIContext().render(
            image, toBitmap: &bytes, rowBytes: side * 4, bounds: image.extent,
            format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return (side, bytes)
    }

    /// Pixels inside the frame that are neither black nor white.
    private func greyCount(_ image: (width: Int, pixels: [UInt8])) -> Int {
        (40..<240).reduce(0) { count, y in
            count + (40..<240).count { (30...225).contains(image.pixels[(y * image.width + $0) * 4]) }
        }
    }

    @Test("Blur softens edges inside the frame and never touches the background", arguments: [
        MotionBlurParameters(zoomAmount: 20, zoomCenter: CGPoint(x: 100, y: 100), panRadius: 0, panAngle: 0),
        MotionBlurParameters(zoomAmount: 0, zoomCenter: .zero, panRadius: 8, panAngle: 0),
        MotionBlurParameters(zoomAmount: 20, zoomCenter: CGPoint(x: 100, y: 100), panRadius: 8, panAngle: 0),
    ])
    func softensOnlyTheFrame(blur: MotionBlurParameters) {
        let sharp = render(.none), blurred = render(blur)
        #expect(sharp.width == 280 && blurred.width == 280)
        #expect(greyCount(sharp) == 0)
        #expect(greyCount(blurred) > 1000, "\(greyCount(blurred))")

        var changedOutside = 0
        for y in 0..<280 {
            for x in 0..<280 where !(40..<240).contains(x) || !(40..<240).contains(y) {
                let i = (y * 280 + x) * 4
                if sharp.pixels[i..<i + 4] != blurred.pixels[i..<i + 4] { changedOutside += 1 }
            }
        }
        #expect(changedOutside == 0)
    }

    @Test("Every level renders differently in a fast Retina zoom", arguments: [3.0, 5.0])
    func levelsRenderDifferently(zoomLevel: Double) {
        let extent = CGRect(origin: .zero, size: Self.retinaSize)
        var stripes = CIImage(color: .white).cropped(to: extent)
        for x in stride(from: 0, to: 3840, by: 480) {
            stripes = CIImage(color: .black).cropped(to: CGRect(x: x, y: 0, width: 240, height: 2160))
                .composited(over: stripes)
        }
        let compositor = FrameCompositor(
            sourceSize: extent.size, backgroundStyle: BackgroundStyle(enabled: false), outputScale: 1
        )
        let step = fastestStep(to: zoomLevel)
        let context = CIContext()
        let bands = MotionBlurLevel.allCases.map { level -> [UInt8] in
            let image = compositor.compose(
                frame: stripes, zoomTransform: step.current, cursorPosition: nil, cursorImage: nil,
                motionBlur: compute(step.previous, step.current, level, size: extent.size)
            )
            var bytes = [UInt8](repeating: 0, count: 3840 * 16 * 4)
            context.render(
                image, toBitmap: &bytes, rowBytes: 3840 * 4,
                bounds: CGRect(x: 0, y: 1072, width: 3840, height: 16),
                format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()
            )
            return bytes
        }
        for (weaker, stronger) in zip(bands, bands.dropFirst()) {
            let total = zip(weaker, stronger).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            let mean = Double(total) / Double(3840 * 16 * 3)
            #expect(mean > 1, "\(mean)")
        }
    }

    @Test("Pan blur follows its angle")
    func panDirection() {
        let vertical = MotionBlurParameters(zoomAmount: 0, zoomCenter: .zero, panRadius: 8, panAngle: .pi / 2)
        #expect(greyCount(render(vertical, vertical: false)) > 1000)
        #expect(greyCount(render(vertical, vertical: true)) < 100)
    }
}
