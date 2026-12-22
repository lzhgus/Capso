import CoreGraphics
import Testing
@testable import RecordingKit

@Suite("RecordingVideoGeometry")
struct RecordingVideoGeometryTests {
    @Test("Uses actual 1x display scale without doubling")
    func dimensionsForOneXDisplay() {
        let dims = RecordingVideoGeometry.dimensions(
            for: CGRect(x: 0, y: 0, width: 863, height: 604),
            pointPixelScale: 1
        )

        #expect(dims == RecordingVideoDimensions(w: 864, h: 604))
    }

    @Test("Uses actual 2x display scale for Retina output")
    func dimensionsForTwoXDisplay() {
        let dims = RecordingVideoGeometry.dimensions(
            for: CGRect(x: 0, y: 0, width: 863, height: 604),
            pointPixelScale: 2
        )

        #expect(dims == RecordingVideoDimensions(w: 1726, h: 1208))
    }

    @Test("Rounds fractional scaled dimensions up to even encoder sizes")
    func dimensionsRoundUpToEvenSizes() {
        let dims = RecordingVideoGeometry.dimensions(
            for: CGRect(x: 0, y: 0, width: 863.5, height: 604.5),
            pointPixelScale: 2
        )

        #expect(dims == RecordingVideoDimensions(w: 1728, h: 1210))
    }

    @Test("Clamps invalid scale to 1x")
    func dimensionsClampScale() {
        let dims = RecordingVideoGeometry.dimensions(
            for: CGRect(x: 0, y: 0, width: 320, height: 241),
            pointPixelScale: 0
        )

        #expect(dims == RecordingVideoDimensions(w: 320, h: 242))
    }
    @Test("Resolution fits the selected pixels without stretching or upscaling")
    func limitsRecordingResolution() {
        let landscape = CGRect(x: 100, y: 80, width: 1440, height: 900)
        let portrait = CGRect(x: 0, y: 0, width: 900, height: 1440)
        #expect(RecordingVideoGeometry.dimensions(for: landscape, pointPixelScale: 2, resolution: .hd1080)
                == RecordingVideoDimensions(w: 1728, h: 1080))
        #expect(RecordingVideoGeometry.dimensions(for: portrait, pointPixelScale: 2, resolution: .hd720)
                == RecordingVideoDimensions(w: 720, h: 1152))
        #expect(RecordingVideoGeometry.dimensions(for: landscape, pointPixelScale: 1, resolution: .uhd4K)
                == RecordingVideoDimensions(w: 1440, h: 900))
        #expect(RecordingVideoGeometry.dimensions(for: portrait, pointPixelScale: 2, resolution: .gif720)
                == RecordingVideoDimensions(w: 450, h: 720))
        let wide = CGRect(x: 0, y: 0, width: 3840, height: 1080)
        #expect(RecordingVideoGeometry.dimensions(for: wide, pointPixelScale: 2, resolution: .uhd4K)
                == RecordingVideoDimensions(w: 3840, h: 1080))
    }

    @Test("Frame interval leaves room for VSync jitter without letting an extra refresh in",
          arguments: [(30, 0.030), (60, 0.015)])
    func minimumFrameInterval(fps: Int, expected: Double) {
        let interval = RecordingVideoGeometry.minimumFrameInterval(forFPS: fps).seconds
        let frame = 1 / Double(fps)
        #expect(abs(interval - expected) < 1e-9)
        #expect(interval > frame / 2)
        #expect(interval < frame - 0.001)
        // The refresh before the wanted one on a 120 Hz display is still skipped.
        #expect(interval > frame - 1.0 / 120)
    }

    @Test("Frame interval stays valid for a zero frame rate")
    func minimumFrameIntervalClampsFPS() {
        #expect(RecordingVideoGeometry.minimumFrameInterval(forFPS: 0).seconds == 0.9)
    }
}
