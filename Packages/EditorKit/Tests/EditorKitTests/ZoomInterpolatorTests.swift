import Testing
import CoreGraphics
import CoreImage
import Foundation
@testable import EditorKit

@Suite("ZoomInterpolator")
struct ZoomInterpolatorTests {

    private static let frameSize = CGSize(width: 1920, height: 1080)

    private func makeInterpolator(segments: [ZoomSegment]) -> ZoomInterpolator {
        ZoomInterpolator(segments: segments, frameSize: Self.frameSize)
    }

    @Test("No zoom segments returns identity transform")
    func noSegmentsReturnsIdentity() {
        let interp = makeInterpolator(segments: [])
        let t = interp.transform(at: 5.0, cursorPosition: (x: 0.5, y: 0.5))
        #expect(t == .identity)
    }

    @Test("Inside zoom segment at full strength returns full zoom")
    func insideSegmentFullStrength() {
        let segment = ZoomSegment(startTime: 2.0, endTime: 8.0, zoomLevel: 2.0, focusMode: .manual(x: 0.5, y: 0.5))
        let interp = makeInterpolator(segments: [segment])
        let t = interp.transform(at: 5.0, cursorPosition: nil)
        #expect(abs(t.scale - 2.0) < 1e-9)
    }

    @Test("Before zoom segment returns identity")
    func beforeSegmentReturnsIdentity() {
        let segment = ZoomSegment(startTime: 5.0, endTime: 10.0, zoomLevel: 2.0)
        let interp = makeInterpolator(segments: [segment])
        let t = interp.transform(at: 1.0, cursorPosition: (x: 0.5, y: 0.5))
        #expect(t == .identity)
    }

    @Test("After zoom segment returns identity")
    func afterSegmentReturnsIdentity() {
        let segment = ZoomSegment(startTime: 2.0, endTime: 5.0, zoomLevel: 2.0)
        let interp = makeInterpolator(segments: [segment])
        let t = interp.transform(at: 8.0, cursorPosition: (x: 0.5, y: 0.5))
        #expect(abs(t.scale - 1.0) < 1e-9)
    }

    @Test("Zoom-in transition is gradual")
    func zoomInTransitionIsGradual() {
        let segment = ZoomSegment(startTime: 2.0, endTime: 8.0, zoomLevel: 2.0, focusMode: .manual(x: 0.5, y: 0.5))
        let interp = makeInterpolator(segments: [segment])
        let earlyTransform = interp.transform(at: 2.1, cursorPosition: nil)
        #expect(earlyTransform.scale > 1.0)
        #expect(earlyTransform.scale < 2.0)
        let laterTransform = interp.transform(at: 2.5, cursorPosition: nil)
        #expect(laterTransform.scale > earlyTransform.scale)
    }

    @Test("Manual focus at off-center position produces non-center focus point")
    func manualFocusOffCenter() {
        // Focus at (0.2, 0.8) → after edge-snap, focus.x < 0.5, focus.y > 0.5
        let segment = ZoomSegment(startTime: 0.0, endTime: 10.0, zoomLevel: 2.0, focusMode: .manual(x: 0.2, y: 0.8))
        let interp = makeInterpolator(segments: [segment])
        let t = interp.transform(at: 5.0, cursorPosition: nil)
        // translateX/Y carry the focus point (0-1). Focus left of center → x < 0.5
        #expect(t.translateX < 0.5)
        // Focus below center → y > 0.5
        #expect(t.translateY > 0.5)
    }

    @Test("Follow cursor mode uses cursor position")
    func followCursorUsesCursorPosition() {
        let segment = ZoomSegment(startTime: 0.0, endTime: 10.0, zoomLevel: 2.0, focusMode: .followCursor)
        let interp = makeInterpolator(segments: [segment])
        let t1 = interp.transform(at: 5.0, cursorPosition: (x: 0.3, y: 0.5))
        let t2 = interp.transform(at: 5.0, cursorPosition: (x: 0.7, y: 0.5))
        #expect(t1.translateX != t2.translateX)
    }

    @Test("Edge snap clamps focus to valid viewport range")
    func edgeSnapClampsFocus() {
        // Focus at corner (0.0, 0.0) with 2x → edge-snapped to viewportHalf = 0.25
        let segment = ZoomSegment(startTime: 0.0, endTime: 10.0, zoomLevel: 2.0, focusMode: .manual(x: 0.0, y: 0.0))
        let interp = makeInterpolator(segments: [segment])
        let t = interp.transform(at: 5.0, cursorPosition: nil)
        // Focus clamped to 0.25 (viewportHalf = 0.5 / 2.0)
        #expect(abs(t.translateX - 0.25) < 1e-9)
        #expect(abs(t.translateY - 0.25) < 1e-9)
    }

    // MARK: - Transitions

    private func scale(_ interp: ZoomInterpolator, at time: Double) -> Double {
        interp.transform(at: time, cursorPosition: nil).scale
    }

    @Test("Zoom-out finishes inside the segment and nothing lingers after it")
    func zoomOutInsideSegment() {
        let interp = makeInterpolator(segments: [
            ZoomSegment(startTime: 2, endTime: 8, zoomLevel: 2, focusMode: .manual(x: 0.5, y: 0.5)),
        ])
        #expect(abs(scale(interp, at: 8 - ZoomInterpolator.rampDuration) - 2) < 1e-9)
        #expect(scale(interp, at: 7.999) < 1.001)
        #expect(interp.transform(at: 8.0, cursorPosition: nil) == .identity)
        #expect(interp.transform(at: 8.3, cursorPosition: nil) == .identity)
    }

    @Test("Ramps ease in and out symmetrically")
    func easeInOut() {
        let interp = makeInterpolator(segments: [
            ZoomSegment(startTime: 2, endTime: 8, zoomLevel: 3, focusMode: .manual(x: 0.5, y: 0.5)),
        ])
        let ramp = ZoomInterpolator.rampDuration
        #expect(abs(scale(interp, at: 2 + ramp / 2) - 2) < 1e-9)
        let early = scale(interp, at: 2 + ramp * 0.1) - 1
        let late = 3 - scale(interp, at: 2 + ramp * 0.9)
        #expect(abs(early - late) < 1e-9)
        #expect(early < 0.02)
    }

    @Test("Short segments split their length between the two ramps")
    func shortSegment() {
        let interp = makeInterpolator(segments: [
            ZoomSegment(startTime: 2.0, endTime: 2.6, zoomLevel: 2, focusMode: .manual(x: 0.5, y: 0.5)),
        ])
        #expect(abs(scale(interp, at: 2.3) - 2) < 1e-9)
        #expect(scale(interp, at: 2.15) > 1.4 && scale(interp, at: 2.15) < 1.6)
    }

    @Test("Edge snap ratio scales with viewportHalf at high zoom levels instead of fixed 25% dead-band")
    func responsiveEdgeSnapScalesWithZoomLevel() {
        let interp = makeInterpolator(segments: [
            ZoomSegment(startTime: 0, endTime: 10, zoomLevel: 4.0, focusMode: .followCursor),
        ])
        // At 4x zoom, viewportHalf = 0.125 and snapRatio = min(0.15, 0.0625) = 0.0625.
        // Cursor at x = 0.05 snaps to 0.125; cursor at x = 0.15 moves smoothly beyond 0.125.
        let snapped = interp.transform(at: 5.0, cursorPosition: (x: 0.05, y: 0.5))
        #expect(abs(snapped.translateX - 0.125) < 1e-9)

        let tracked = interp.transform(at: 5.0, cursorPosition: (x: 0.15, y: 0.5))
        #expect(tracked.translateX > 0.125 && tracked.translateX < 0.3)

        let farEdge = interp.transform(at: 5.0, cursorPosition: (x: 0.98, y: 0.5))
        #expect(abs(farEdge.translateX - 0.875) < 1e-9)
    }

    @Test("FollowPath cache reuses cached paths across zoomLevel edits and invalidates on timing or revision change")
    func followPathCacheReusesAcrossZoomLevelChanges() {
        let timeline = SmoothedCursorTimeline(
            xs: (0...100).map { Double($0) < 50 ? 0.2 : 0.8 },
            ys: Array(repeating: 0.5, count: 101),
            sampleInterval: 0.1,
            duration: 10.0
        )
        let segmentID = UUID()
        var cache: [ZoomInterpolator.FollowPathCacheKey: CursorFollowPath] = [:]

        let seg1 = ZoomSegment(id: segmentID, startTime: 1.0, endTime: 9.0, zoomLevel: 2.0, focusMode: .followCursor)
        let interp1 = ZoomInterpolator(
            segments: [seg1],
            frameSize: Self.frameSize,
            cursorTimeline: timeline,
            cropRect: nil,
            cursorTimelineRevision: 1,
            followPathCache: &cache
        )
        #expect(cache.count == 1)

        // Changing zoomLevel alone preserves the exact cache key.
        let seg2 = ZoomSegment(id: segmentID, startTime: 1.0, endTime: 9.0, zoomLevel: 3.0, focusMode: .followCursor)
        let interp2 = ZoomInterpolator(
            segments: [seg2],
            frameSize: Self.frameSize,
            cursorTimeline: timeline,
            cropRect: nil,
            cursorTimelineRevision: 1,
            followPathCache: &cache
        )
        #expect(cache.count == 1)
        let expectedKey = ZoomInterpolator.FollowPathCacheKey(
            segmentID: segmentID,
            startTime: 1.0,
            endTime: 9.0,
            cropRect: nil,
            cursorTimelineRevision: 1
        )
        #expect(cache[expectedKey] != nil)
        #expect(abs(interp1.transform(at: 7.0, cursorPosition: nil).scale - 2.0) < 1e-9)
        #expect(abs(interp2.transform(at: 7.0, cursorPosition: nil).scale - 3.0) < 1e-9)

        // Changing cursorTimelineRevision replaces the cache entry and prunes the old one.
        _ = ZoomInterpolator(
            segments: [seg2],
            frameSize: Self.frameSize,
            cursorTimeline: timeline,
            cropRect: nil,
            cursorTimelineRevision: 2,
            followPathCache: &cache
        )
        #expect(cache.count == 1)
        #expect(cache[expectedKey] == nil)
    }

    @Test("Back-to-back segments move between zooms without returning to 1x")
    func backToBack() {
        let interp = makeInterpolator(segments: [
            ZoomSegment(startTime: 2, endTime: 5, zoomLevel: 2, focusMode: .manual(x: 0.3, y: 0.5)),
            ZoomSegment(startTime: 5, endTime: 9, zoomLevel: 3, focusMode: .manual(x: 0.7, y: 0.5)),
        ])
        var previous = scale(interp, at: 4.5)
        for step in 1...100 {
            let s = scale(interp, at: 4.5 + Double(step) * 0.01)
            #expect(s >= 2 - 1e-9)
            #expect(abs(s - previous) < 0.08)
            previous = s
        }
        #expect(abs(scale(interp, at: 5 + ZoomInterpolator.rampDuration) - 3) < 1e-9)
    }

    @Test("A segment at the very start is fully zoomed from the first frame")
    func segmentAtStart() {
        let interp = makeInterpolator(segments: [
            ZoomSegment(startTime: 0, endTime: 4, zoomLevel: 2, focusMode: .manual(x: 0.5, y: 0.5)),
        ])
        #expect(abs(scale(interp, at: 0) - 2) < 1e-9)
    }

    @Test("The viewport stays inside the frame during a ramp toward an edge")
    func viewportInsideFrameDuringRamp() {
        let interp = makeInterpolator(segments: [
            ZoomSegment(startTime: 1, endTime: 6, zoomLevel: 2.5, focusMode: .manual(x: 0.0, y: 1.0)),
        ])
        for step in 0...100 {
            let t = interp.transform(at: 1 + Double(step) * 0.01, cursorPosition: nil)
            let half = 0.5 / t.scale
            #expect(t.translateX >= half - 1e-9 && t.translateX <= 1 - half + 1e-9)
            #expect(t.translateY >= half - 1e-9 && t.translateY <= 1 - half + 1e-9)
        }
    }

    @Test("Segments separated by a tiny gap or overlapping never dip below the lower zoom", arguments: [
        (5.0, 5.03),
        (5.0, 4.2),
    ])
    func nearlyTouchingOrOverlapping(firstEnd: Double, secondStart: Double) {
        let interp = makeInterpolator(segments: [
            ZoomSegment(startTime: 2, endTime: firstEnd, zoomLevel: 2, focusMode: .manual(x: 0.3, y: 0.5)),
            ZoomSegment(startTime: secondStart, endTime: 9, zoomLevel: 3, focusMode: .manual(x: 0.7, y: 0.5)),
        ])
        for step in 0...300 {
            let time = 3.0 + Double(step) * 0.01
            #expect(scale(interp, at: time) >= 2 - 1e-9, "dipped at \(time)")
        }
    }

    @Test("Scale never jumps when segments overlap, start during a ramp, or nest", arguments: [
        [(2.0, 8.0, 2.0), (2.3, 9.0, 3.0)],
        [(2.0, 9.0, 2.0), (4.0, 5.0, 3.0)],
        [(2.0, 6.0, 3.0), (5.0, 9.0, 2.0)],
    ])
    func noJumps(spec: [(Double, Double, Double)]) {
        let interp = makeInterpolator(segments: spec.map {
            ZoomSegment(startTime: $0.0, endTime: $0.1, zoomLevel: $0.2, focusMode: .manual(x: 0.5, y: 0.5))
        })
        var previous = scale(interp, at: 1.0)
        for step in 1...10_000 {
            let time = 1.0 + Double(step) * 0.001
            let s = scale(interp, at: time)
            #expect(abs(s - previous) < 0.02, "jumped at \(time) from \(previous) to \(s)")
            previous = s
        }
    }

    // MARK: - Cropped Follow-Cursor Zoom

    @Test("Follow-cursor zoom maps focus and edge clamping into cropped coordinates")
    func followCursorZoomMapsIntoCroppedCoordinates() {
        let rightHalf = NormalizedRect(x: 0.5, y: 0.0, width: 0.5, height: 1.0)
        let segment = ZoomSegment(startTime: 0.0, endTime: 10.0, zoomLevel: 2.0, focusMode: .followCursor)

        // 1. Cursor at source (0.75, 0.5) is centered inside the right-half crop -> focus must be (0.5, 0.5).
        let centeredTimeline = SmoothedCursorTimeline(
            xs: Array(repeating: 0.75, count: 101),
            ys: Array(repeating: 0.5, count: 101),
            sampleInterval: 0.1,
            duration: 10.0
        )
        let interpWithTimeline = ZoomInterpolator(
            segments: [segment],
            frameSize: Self.frameSize,
            cursorTimeline: centeredTimeline,
            cropRect: rightHalf
        )
        let tTimeline = interpWithTimeline.transform(at: 5.0, cursorPosition: (x: 0.75, y: 0.5))
        #expect(abs(tTimeline.scale - 2.0) < 1e-9)
        #expect(abs(tTimeline.translateX - 0.5) < 1e-9)
        #expect(abs(tTimeline.translateY - 0.5) < 1e-9)

        // Fallback path (no prebuilt cursorTimeline): must also remap cursorPosition into cropped space.
        let interpFallback = ZoomInterpolator(
            segments: [segment],
            frameSize: Self.frameSize,
            cursorTimeline: nil,
            cropRect: rightHalf
        )
        let tFallback = interpFallback.transform(at: 5.0, cursorPosition: (x: 0.75, y: 0.5))
        #expect(abs(tFallback.scale - 2.0) < 1e-9)
        #expect(abs(tFallback.translateX - 0.5) < 1e-9)
        #expect(abs(tFallback.translateY - 0.5) < 1e-9)

        // Rebuilding an uncropped interpolator with `withCropRect` produces identical cropped focus.
        let uncropped = ZoomInterpolator(
            segments: [segment],
            frameSize: Self.frameSize,
            cursorTimeline: centeredTimeline
        )
        let remapped = uncropped.withCropRect(rightHalf, cursorTimeline: centeredTimeline)
        let tRemapped = remapped.transform(at: 5.0, cursorPosition: (x: 0.75, y: 0.5))
        #expect(abs(tRemapped.translateX - 0.5) < 1e-9)
        #expect(abs(tRemapped.translateY - 0.5) < 1e-9)

        // 2. Edge clamping in cropped space: source x = 0.55 maps to cropped x = 0.10 <= 0.25 -> snaps to 0.25.
        let edgeTimeline = SmoothedCursorTimeline(
            xs: Array(repeating: 0.55, count: 101),
            ys: Array(repeating: 0.5, count: 101),
            sampleInterval: 0.1,
            duration: 10.0
        )
        let edgeInterpTimeline = ZoomInterpolator(
            segments: [segment],
            frameSize: Self.frameSize,
            cursorTimeline: edgeTimeline,
            cropRect: rightHalf
        )
        let tEdgeTimeline = edgeInterpTimeline.transform(at: 5.0, cursorPosition: (x: 0.55, y: 0.5))
        #expect(abs(tEdgeTimeline.translateX - 0.25) < 1e-9)
        #expect(abs(tEdgeTimeline.translateY - 0.5) < 1e-9)

        let tEdgeFallback = interpFallback.transform(at: 5.0, cursorPosition: (x: 0.55, y: 0.5))
        #expect(abs(tEdgeFallback.translateX - 0.25) < 1e-9)
        #expect(abs(tEdgeFallback.translateY - 0.5) < 1e-9)

        // 3. Manual focus remains in cropped coordinates untouched.
        let manualSegment = ZoomSegment(startTime: 0.0, endTime: 10.0, zoomLevel: 2.0, focusMode: .manual(x: 0.5, y: 0.5))
        let manualInterp = ZoomInterpolator(segments: [manualSegment], frameSize: Self.frameSize, cropRect: rightHalf)
        let tManual = manualInterp.transform(at: 5.0, cursorPosition: nil)
        #expect(abs(tManual.translateX - 0.5) < 1e-9)
        #expect(abs(tManual.translateY - 0.5) < 1e-9)
    }

    @Test("FrameCompositor with right-half crop and 2x follow-cursor zoom centers marker at source (0.75, 0.5)")
    func frameCompositorWithCroppedFollowCursorZoomCentersMarker() {
        let sourceSize = CGSize(width: 200, height: 100)
        let rightHalf = NormalizedRect(x: 0.5, y: 0.0, width: 0.5, height: 1.0)
        let segment = ZoomSegment(startTime: 0.0, endTime: 10.0, zoomLevel: 2.0, focusMode: .followCursor)
        let timeline = SmoothedCursorTimeline(
            xs: Array(repeating: 0.75, count: 101),
            ys: Array(repeating: 0.5, count: 101),
            sampleInterval: 0.1,
            duration: 10.0
        )

        let interpolator = ZoomInterpolator(
            segments: [segment],
            frameSize: sourceSize,
            cursorTimeline: timeline,
            cropRect: rightHalf
        )
        let compositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0,
            cropRect: rightHalf
        )

        // Build a 200x100 black image with a bright red 10x10 marker centered at source (0.75, 0.5) -> (150, 50).
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(origin: .zero, size: sourceSize))
        let marker = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(x: 145, y: 45, width: 10, height: 10))
        let sourceFrame = marker.composited(over: black).cropped(to: CGRect(origin: .zero, size: sourceSize))

        let transform = interpolator.transform(at: 5.0, cursorPosition: (x: 0.75, y: 0.5))
        let composed = compositor.compose(
            frame: sourceFrame,
            zoomTransform: transform,
            cursorPosition: CGPoint(x: 0.75, y: 0.5),
            cursorImage: nil
        )

        let outW = Int(compositor.outputSize.width)
        let outH = Int(compositor.outputSize.height)
        #expect(outW == 100)
        #expect(outH == 100)

        var rgba = [UInt8](repeating: 0, count: outW * outH * 4)
        let ciContext = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()])
        ciContext.render(
            composed,
            toBitmap: &rgba,
            rowBytes: outW * 4,
            bounds: CGRect(x: 0, y: 0, width: outW, height: outH),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        func pixel(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let off = (y * outW + x) * 4
            return (rgba[off], rgba[off + 1], rgba[off + 2])
        }

        let center = pixel(outW / 2, outH / 2)
        let leftEdge = pixel(2, outH / 2)
        #expect(center.r > 220 && center.g < 30 && center.b < 30, "Expected red marker centered at output center, got \(center)")
        #expect(leftEdge.r < 30 && leftEdge.g < 30 && leftEdge.b < 30, "Expected left edge to be black (not marker), got \(leftEdge)")
    }
}
