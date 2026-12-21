// Packages/AnnotationKit/Tests/AnnotationKitTests/FreehandObjectTests.swift
import Testing
import Foundation
import CoreGraphics
@testable import AnnotationKit

@Suite("FreehandObject")
struct FreehandObjectTests {
    @Test("Incremental addPoint matches batch BezierSmoothing path, bounds, and rendered pixels")
    func incrementalMatchesBatchAndExport() throws {
        let style = StrokeStyle(color: .yellow, lineWidth: 10, opacity: 0.4)
        let sampledPoints: [CGPoint] = (0..<24).map { i in
            let t = CGFloat(i)
            return CGPoint(
                x: 24 + t * 11.5,
                y: 90 + sin(t * 0.45) * 42 + cos(t * 0.2) * 14
            )
        }

        let incremental = FreehandObject(style: style)
        for point in sampledPoints {
            _ = incremental.addPointReturningDirtyRect(point, minimumDistance: 0)
        }

        let batch = FreehandObject(points: sampledPoints, style: style)
        let referencePath = referenceSmoothPath(from: sampledPoints)

        #expect(incremental.points == sampledPoints)
        #expect(incremental.smoothPath == referencePath)
        #expect(batch.smoothPath == referencePath)

        let expectedBounds = referencePath.boundingBoxOfPath.insetBy(dx: -style.lineWidth, dy: -style.lineWidth)
        assertRectEqual(incremental.bounds, expectedBounds, accuracy: 0.001)
        assertRectEqual(batch.bounds, expectedBounds, accuracy: 0.001)

        // Compare pixel-for-pixel rendering with translucent highlighter opacity
        // (catches any double-blending seam between committedPath and tailSegment).
        let canvasSize = CGSize(width: 340, height: 200)
        let incrementalPixels = try renderPixels(size: canvasSize) { ctx in
            incremental.render(in: ctx)
        }
        let batchPixels = try renderPixels(size: canvasSize) { ctx in
            batch.render(in: ctx)
        }
        #expect(incrementalPixels == batchPixels)

        // Also verify AnnotationRenderer export matches incremental rendering.
        let baseImage = try makeSolidImage(width: 340, height: 200)
        let renderedIncremental = try #require(
            AnnotationRenderer.render(sourceImage: baseImage, objects: [incremental])
        )
        let renderedBatch = try #require(
            AnnotationRenderer.render(sourceImage: baseImage, objects: [batch])
        )
        #expect(try imagePixels(renderedIncremental) == imagePixels(renderedBatch))
    }

    @Test("Incremental path matches batch for 0, 1, 2, 3, and 4 points")
    func smallPointCountsMatchBatch() {
        let allPoints = [
            CGPoint(x: 10, y: 20),
            CGPoint(x: 40, y: 25),
            CGPoint(x: 70, y: 65),
            CGPoint(x: 110, y: 30),
        ]

        let incremental = FreehandObject(style: StrokeStyle(lineWidth: 4))
        #expect(incremental.bounds.isNull)
        #expect(incremental.smoothPath == referenceSmoothPath(from: []))

        for count in 1...allPoints.count {
            _ = incremental.addPointReturningDirtyRect(allPoints[count - 1], minimumDistance: 0)
            let prefix = Array(allPoints.prefix(count))
            let reference = referenceSmoothPath(from: prefix)
            #expect(incremental.smoothPath == reference)
            assertRectEqual(
                incremental.bounds,
                reference.boundingBoxOfPath.insetBy(dx: -4, dy: -4),
                accuracy: 0.001
            )
        }
    }

    @Test("addPointReturningDirtyRect decimates redundant nearby points below minimumDistance")
    func pointDecimation() {
        let stroke = FreehandObject(style: StrokeStyle(lineWidth: 4))

        #expect(stroke.addPointReturningDirtyRect(CGPoint(x: 10, y: 10), minimumDistance: 2.0) != nil)
        #expect(stroke.addPointReturningDirtyRect(CGPoint(x: 10, y: 10), minimumDistance: 2.0) == nil)
        #expect(stroke.addPointReturningDirtyRect(CGPoint(x: 11.2, y: 11.0), minimumDistance: 2.0) == nil)
        #expect(stroke.points.count == 1)

        // Distance = 2.5 >= 2.0 -> accepted
        #expect(stroke.addPointReturningDirtyRect(CGPoint(x: 12.5, y: 10), minimumDistance: 2.0) != nil)
        #expect(stroke.points.count == 2)

        // Zoom-aware spacing scales inversely with zoom and clamps cleanly.
        #expect(FreehandObject.minimumPointDistance(forZoomScale: 0.5) > FreehandObject.defaultMinimumPointDistance)
        #expect(FreehandObject.minimumPointDistance(forZoomScale: 4.0) == 0.5)
    }

    @Test("addPointReturningDirtyRect covers all changed pixels on each incremental step")
    func incrementalDirtyRectCoversChangedPixels() throws {
        let style = StrokeStyle(color: .red, lineWidth: 6, opacity: 1)
        let stroke = FreehandObject(style: style)
        let size = CGSize(width: 240, height: 160)
        let points = [
            CGPoint(x: 20, y: 80),
            CGPoint(x: 60, y: 40),
            CGPoint(x: 110, y: 120),
            CGPoint(x: 160, y: 50),
            CGPoint(x: 210, y: 100),
        ]

        var previousPixels = try renderPixels(size: size) { ctx in
            stroke.render(in: ctx)
        }

        for point in points {
            let dirtyRect = try #require(stroke.addPointReturningDirtyRect(point, minimumDistance: 0))
            let nextPixels = try renderPixels(size: size) { ctx in
                stroke.render(in: ctx)
            }

            // Every meaningfully changed pixel must lie within dirtyRect
            // (CoreGraphics's fixed-point Bezier rasterizer can vary by ±1/255 on
            // anti-aliased edge pixels when the overall path bounding box grows).
            let allowed = dirtyRect.insetBy(dx: -1.5, dy: -1.5)
            let width = Int(size.width)
            let height = Int(size.height)
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    let maxDiff = max(
                        abs(Int(previousPixels[offset]) - Int(nextPixels[offset])),
                        abs(Int(previousPixels[offset + 1]) - Int(nextPixels[offset + 1])),
                        abs(Int(previousPixels[offset + 2]) - Int(nextPixels[offset + 2])),
                        abs(Int(previousPixels[offset + 3]) - Int(nextPixels[offset + 3]))
                    )
                    if maxDiff > 2 {
                        #expect(
                            allowed.contains(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)),
                            "Changed pixel (\(x), \(y)) diff=\(maxDiff) fell outside dirtyRect \(allowed)"
                        )
                    }
                }
            }
            previousPixels = nextPixels
        }
    }

    @Test("hitTest caches strokedPath and invalidates on move, scale/resize, lineWidth, and addPoint")
    func strokedPathCacheLifecycle() throws {
        let stroke = FreehandObject(
            points: [
                CGPoint(x: 20, y: 20),
                CGPoint(x: 60, y: 20),
                CGPoint(x: 100, y: 20),
            ],
            style: StrokeStyle(lineWidth: 4)
        )

        #expect(stroke.cachedStrokedPathRef == nil)
        #expect(stroke.hitTest(point: CGPoint(x: 60, y: 20), threshold: 5))
        let firstRef = try #require(stroke.cachedStrokedPathRef)

        // Repeated hit tests with same threshold reuse exact same stroked CGPath.
        #expect(stroke.hitTest(point: CGPoint(x: 40, y: 22), threshold: 5))
        #expect(!stroke.hitTest(point: CGPoint(x: 60, y: 31), threshold: 5))
        let secondRef = try #require(stroke.cachedStrokedPathRef)
        #expect(firstRef === secondRef)

        // Changing lineWidth invalidates stroked path cache and expands hit area.
        stroke.style.lineWidth = 24
        #expect(stroke.cachedStrokedPathRef == nil)
        #expect(stroke.hitTest(point: CGPoint(x: 60, y: 31), threshold: 5))
        let widenedRef = try #require(stroke.cachedStrokedPathRef)
        #expect(widenedRef !== firstRef)

        // Translating via move(by:) translates the cached stroked path directly so the
        // next mouseMoved hitTest reuses it without re-running CGPath.copy(strokingWithWidth:).
        stroke.move(by: CGSize(width: 0, height: 100))
        let translatedRef = try #require(stroke.cachedStrokedPathRef)
        #expect(translatedRef !== widenedRef)
        #expect(!stroke.hitTest(point: CGPoint(x: 60, y: 20), threshold: 5))
        #expect(stroke.hitTest(point: CGPoint(x: 60, y: 120), threshold: 5))
        let movedRef = try #require(stroke.cachedStrokedPathRef)
        #expect(movedRef === translatedRef)

        // Scaling points externally (as resizeObject does) + invalidateCache() updates hit zone.
        for i in 0..<stroke.points.count {
            stroke.points[i].x *= 2
            stroke.points[i].y *= 2
        }
        stroke.invalidateCache()
        #expect(stroke.cachedStrokedPathRef == nil)
        #expect(!stroke.hitTest(point: CGPoint(x: 60, y: 120), threshold: 5))
        #expect(stroke.hitTest(point: CGPoint(x: 120, y: 240), threshold: 5))
        let scaledRef = try #require(stroke.cachedStrokedPathRef)
        #expect(scaledRef !== movedRef)

        // Appending a new point invalidates stroked path cache and extends hit zone.
        _ = stroke.addPointReturningDirtyRect(CGPoint(x: 260, y: 240), minimumDistance: 0)
        #expect(stroke.cachedStrokedPathRef == nil)
        #expect(stroke.hitTest(point: CGPoint(x: 240, y: 240), threshold: 5))
    }

    @Test("addPointReturningDirtyRect appends into reserved points storage without triggering CoW reallocation")
    func incrementalAppendAvoidsCopyOnWriteBufferCopy() throws {
        let stroke = FreehandObject(style: StrokeStyle(lineWidth: 5))
        stroke.points.reserveCapacity(128)
        #expect(stroke.addPointReturningDirtyRect(CGPoint(x: 0, y: 0), minimumDistance: 0) != nil)

        let initialCapacity = stroke.points.capacity
        #expect(initialCapacity >= 128)
        let initialBaseAddress = try #require(
            stroke.points.withUnsafeBufferPointer { $0.baseAddress }
        )

        for i in 1..<100 {
            let dirtyRect = stroke.addPointReturningDirtyRect(
                CGPoint(x: CGFloat(i) * 4, y: sin(CGFloat(i) * 0.2) * 30),
                minimumDistance: 0
            )
            #expect(dirtyRect != nil)
            let currentBaseAddress = stroke.points.withUnsafeBufferPointer { $0.baseAddress }
            #expect(
                currentBaseAddress == initialBaseAddress,
                "Expected in-place append without CoW reallocation at point index \(i)"
            )
        }

        let referencePath = referenceSmoothPath(from: stroke.points)
        #expect(stroke.smoothPath == referencePath)
    }

    @Test("addPointReturningDirtyRect after pre-populated points rebuilds incremental state and stays accurate")
    func appendAfterPrePopulatedPoints() throws {
        let initialPoints = [
            CGPoint(x: 10, y: 20),
            CGPoint(x: 40, y: 60),
            CGPoint(x: 80, y: 30),
        ]
        let stroke = FreehandObject(points: initialPoints, style: StrokeStyle(lineWidth: 6))
        let dirty1 = try #require(stroke.addPointReturningDirtyRect(CGPoint(x: 120, y: 70), minimumDistance: 0))
        let dirty2 = try #require(stroke.addPointReturningDirtyRect(CGPoint(x: 160, y: 40), minimumDistance: 0))

        #expect(!dirty1.isNull)
        #expect(!dirty2.isNull)
        let expectedPath = referenceSmoothPath(from: stroke.points)
        #expect(stroke.smoothPath == expectedPath)
        assertRectEqual(
            stroke.bounds,
            expectedPath.boundingBoxOfPath.insetBy(dx: -6, dy: -6),
            accuracy: 0.001
        )
    }

    @Test("copy stays isolated across mutations on original or copy")
    func copyIsolation() throws {
        let original = FreehandObject(
            points: [
                CGPoint(x: 10, y: 10),
                CGPoint(x: 50, y: 30),
                CGPoint(x: 90, y: 10),
            ],
            style: StrokeStyle(lineWidth: 6)
        )
        // Populate caches before copying.
        #expect(original.hitTest(point: CGPoint(x: 50, y: 30), threshold: 4))

        let copied = try #require(original.copy() as? FreehandObject)
        #expect(copied.cachedStrokedPathRef == nil)
        #expect(copied.hitTest(point: CGPoint(x: 50, y: 30), threshold: 4))

        original.move(by: CGSize(width: 200, height: 200))
        _ = original.addPointReturningDirtyRect(CGPoint(x: 330, y: 210), minimumDistance: 0)

        #expect(copied.hitTest(point: CGPoint(x: 50, y: 30), threshold: 4))
        #expect(!copied.hitTest(point: CGPoint(x: 250, y: 230), threshold: 4))
        #expect(original.hitTest(point: CGPoint(x: 250, y: 230), threshold: 4))
    }

    @Test("scalePoints rescales all points in a single batched mutation and updates bounds and hitTest")
    func scalePointsBatchedResize() throws {
        let originalPoints = [
            CGPoint(x: 10, y: 20),
            CGPoint(x: 60, y: 40),
            CGPoint(x: 110, y: 70),
        ]
        let stroke = FreehandObject(points: originalPoints, style: StrokeStyle(lineWidth: 4))
        let originalBounds = CGRect(x: 10, y: 20, width: 100, height: 50)
        let targetBounds = CGRect(x: 50, y: 100, width: 200, height: 100)

        stroke.scalePoints(from: originalPoints, originalBounds: originalBounds, to: targetBounds)

        #expect(stroke.points == [
            CGPoint(x: 50, y: 100),
            CGPoint(x: 150, y: 140),
            CGPoint(x: 250, y: 200),
        ])
        #expect(stroke.hitTest(point: CGPoint(x: 150, y: 140), threshold: 5))
        #expect(!stroke.hitTest(point: CGPoint(x: 60, y: 40), threshold: 5))
    }

    // MARK: - Helpers

    private func referenceSmoothPath(from points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard points.count >= 2 else {
            if let p = points.first { path.move(to: p) }
            return path
        }
        path.move(to: points[0])
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<points.count {
            let segment = BezierSmoothing.cubicSegment(in: points, at: i)
            path.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
        }
        return path
    }

    private func assertRectEqual(_ actual: CGRect, _ expected: CGRect, accuracy: CGFloat) {
        #expect(abs(actual.minX - expected.minX) <= accuracy)
        #expect(abs(actual.minY - expected.minY) <= accuracy)
        #expect(abs(actual.width - expected.width) <= accuracy)
        #expect(abs(actual.height - expected.height) <= accuracy)
    }

    private func renderPixels(size: CGSize, draw: (CGContext) -> Void) throws -> [UInt8] {
        let width = Int(size.width)
        let height = Int(size.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        draw(ctx)
        return pixels
    }

    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.15, green: 0.2, blue: 0.25, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func imagePixels(_ image: CGImage) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = try #require(CGContext(
            data: &pixels,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels
    }
}
