import CoreGraphics
import Foundation
import os
import Synchronization

public final class FreehandObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    /// Default minimum distance (in image pixels) between consecutive sampled
    /// points when drawing freehand strokes.
    public static let defaultMinimumPointDistance: CGFloat = 1.5

    /// Computes a zoom-aware minimum sampling distance in image pixels so
    /// zoomed-out 4K/5K strokes skip sub-point jitter while zoomed-in strokes
    /// preserve fine detail.
    public static func minimumPointDistance(forZoomScale zoomScale: CGFloat) -> CGFloat {
        let scale = max(zoomScale, 0.1)
        return max(0.5, defaultMinimumPointDistance / scale)
    }

    private enum TailSegment {
        case line(from: CGPoint, to: CGPoint)
        case cubic(from: CGPoint, segment: BezierSmoothing.CubicSegment)

        func translated(by delta: CGSize) -> TailSegment {
            switch self {
            case let .line(from, to):
                return .line(
                    from: CGPoint(x: from.x + delta.width, y: from.y + delta.height),
                    to: CGPoint(x: to.x + delta.width, y: to.y + delta.height)
                )
            case let .cubic(from, segment):
                return .cubic(
                    from: CGPoint(x: from.x + delta.width, y: from.y + delta.height),
                    segment: BezierSmoothing.CubicSegment(
                        end: CGPoint(x: segment.end.x + delta.width, y: segment.end.y + delta.height),
                        control1: CGPoint(x: segment.control1.x + delta.width, y: segment.control1.y + delta.height),
                        control2: CGPoint(x: segment.control2.x + delta.width, y: segment.control2.y + delta.height)
                    )
                )
            }
        }
    }

    private final class IncrementalPathState {
        var committedPath: CGMutablePath
        var committedBounds: CGRect
        var tailSegment: TailSegment?
        var tailBounds: CGRect
        var pointCount: Int

        init(
            committedPath: CGMutablePath,
            committedBounds: CGRect,
            tailSegment: TailSegment?,
            tailBounds: CGRect,
            pointCount: Int
        ) {
            self.committedPath = committedPath
            self.committedBounds = committedBounds
            self.tailSegment = tailSegment
            self.tailBounds = tailBounds
            self.pointCount = pointCount
        }

        var totalPathBounds: CGRect {
            committedBounds.union(tailBounds)
        }
    }

    private struct StrokedPathCache {
        let strokeWidth: CGFloat
        let path: CGPath
    }

    private struct PathCacheState: @unchecked Sendable {
        var incrementalState: IncrementalPathState?
        var cachedFullPath: CGPath?
        var cachedFullPathBounds: CGRect?
        var cachedFullPathPointCount: Int = 0
        var cachedStrokedPath: StrokedPathCache?
    }

    public let id = ObjectID()
    internal let spatialTag = AnnotationMutationTracker.allocateTag()
    private let _mutationRevision = Atomic<UInt64>(0)
    internal var lastCapturedDragSessionID: UInt64 = 0

    internal var mutationRevision: UInt64 {
        _mutationRevision.load(ordering: .relaxed)
    }

    @inline(__always)
    private func willMutate() {
        AnnotationMutationTracker.willMutate(self)
    }

    @inline(__always)
    private func didMutate() {
        _mutationRevision.wrappingAdd(1, ordering: .relaxed)
        AnnotationMutationTracker.didMutate(tag: spatialTag)
    }

    public var style: StrokeStyle {
        willSet { willMutate() }
        didSet {
            if style.lineWidth != oldValue.lineWidth {
                cacheLock.withLock { state in
                    state.cachedStrokedPath = nil
                }
            }
            didMutate()
        }
    }
    private var _points: [CGPoint]
    public var points: [CGPoint] {
        get { _points }
        set {
            willMutate()
            _points = newValue
            invalidateCache()
            didMutate()
        }
    }

    private let cacheLock = OSAllocatedUnfairLock(initialState: PathCacheState())

    public init(points: [CGPoint] = [], style: StrokeStyle = StrokeStyle()) {
        self._points = points
        self.style = style
    }

    /// Appends `point` with distance decimation and returns the affected
    /// image-coordinate dirty rectangle (already padded for stroke width),
    /// or `nil` when the point was decimated.
    public func addPointReturningDirtyRect(
        _ point: CGPoint,
        minimumDistance: CGFloat = FreehandObject.defaultMinimumPointDistance
    ) -> CGRect? {
        if let last = _points.last, minimumDistance > 0 {
            let dx = point.x - last.x
            let dy = point.y - last.y
            if dx * dx + dy * dy < minimumDistance * minimumDistance {
                return nil
            }
        }

        willMutate()
        let countBeforeAppend = _points.count
        _points.append(point)
        let padding = max(style.lineWidth, 1)

        let changedPathBounds: CGRect = cacheLock.withLock { state in
            let dirtyPathRect: CGRect
            if let existing = state.incrementalState, existing.pointCount == countBeforeAppend {
                dirtyPathRect = Self.appendLatestPoint(in: _points, to: existing)
            } else {
                let rebuilt = Self.buildIncrementalState(from: _points)
                state.incrementalState = rebuilt
                dirtyPathRect = rebuilt.totalPathBounds
            }

            state.cachedFullPath = nil
            state.cachedFullPathBounds = nil
            state.cachedFullPathPointCount = 0
            state.cachedStrokedPath = nil
            return dirtyPathRect
        }
        didMutate()

        guard !changedPathBounds.isNull else { return nil }
        return changedPathBounds.insetBy(dx: -padding, dy: -padding)
    }

    /// Scales `originalPoints` from `originalBounds` into `targetBounds` in a
    /// single batched mutation, avoiding `2 × N` `didSet` cache invalidations
    /// and lock acquisitions during interactive resize drags.
    public func scalePoints(
        from originalPoints: [CGPoint],
        originalBounds: CGRect,
        to targetBounds: CGRect
    ) {
        guard originalBounds.width > 0, originalBounds.height > 0 else { return }
        let count = min(_points.count, originalPoints.count)
        guard count > 0 else { return }
        let scaleX = targetBounds.width / originalBounds.width
        let scaleY = targetBounds.height / originalBounds.height

        willMutate()
        for i in 0..<count {
            _points[i] = CGPoint(
                x: targetBounds.origin.x + (originalPoints[i].x - originalBounds.origin.x) * scaleX,
                y: targetBounds.origin.y + (originalPoints[i].y - originalBounds.origin.y) * scaleY
            )
        }
        invalidateCache()
        didMutate()
    }

    /// Invalidate cached smoothed path and hit-test stroked path after external point mutations.
    public func invalidateCache() {
        cacheLock.withLock { state in
            state.incrementalState = nil
            state.cachedFullPath = nil
            state.cachedFullPathBounds = nil
            state.cachedFullPathPointCount = 0
            state.cachedStrokedPath = nil
        }
    }

    internal var smoothPath: CGPath {
        let snapshotPoints = points
        return cacheLock.withLockUnchecked { state in
            Self.smoothPathLocked(for: snapshotPoints, state: &state)
        }
    }

    internal var cachedStrokedPathRef: CGPath? {
        cacheLock.withLockUnchecked { $0.cachedStrokedPath?.path }
    }

    public var bounds: CGRect {
        let snapshotPoints = points
        let lineWidth = style.lineWidth
        let pathBounds: CGRect = cacheLock.withLock { state in
            if let cachedBounds = state.cachedFullPathBounds, state.cachedFullPathPointCount == snapshotPoints.count {
                return cachedBounds
            }
            let inc = Self.ensureIncrementalStateLocked(for: snapshotPoints, state: &state)
            return inc.totalPathBounds
        }
        return pathBounds.insetBy(dx: -lineWidth, dy: -lineWidth)
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        guard bounds.insetBy(dx: -threshold, dy: -threshold).contains(point) else { return false }
        let snapshotPoints = points
        let strokeWidth = style.lineWidth + threshold * 2
        let strokedPath: CGPath = cacheLock.withLockUnchecked { state in
            if let cached = state.cachedStrokedPath,
               cached.strokeWidth == strokeWidth,
               (state.cachedFullPathPointCount == snapshotPoints.count || state.incrementalState?.pointCount == snapshotPoints.count) {
                return cached.path
            }
            let basePath = Self.smoothPathLocked(for: snapshotPoints, state: &state)
            let stroked = basePath.copy(
                strokingWithWidth: strokeWidth,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 0
            )
            state.cachedStrokedPath = StrokedPathCache(strokeWidth: strokeWidth, path: stroked)
            return stroked
        }
        return strokedPath.contains(point)
    }

    public func render(in ctx: CGContext) {
        let snapshotPoints = points
        ctx.saveGState()
        ctx.setStrokeColor(style.color.cgColor)
        ctx.setLineWidth(style.lineWidth)
        ctx.setAlpha(style.opacity)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        cacheLock.withLockUnchecked { state in
            if let fullPath = state.cachedFullPath, state.cachedFullPathPointCount == snapshotPoints.count {
                ctx.addPath(fullPath)
            } else {
                let inc = Self.ensureIncrementalStateLocked(for: snapshotPoints, state: &state)
                ctx.addPath(inc.committedPath)
                switch inc.tailSegment {
                case let .line(_, to):
                    ctx.addLine(to: to)
                case let .cubic(_, segment):
                    ctx.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
                case nil:
                    break
                }
            }
        }

        ctx.strokePath()
        ctx.restoreGState()
    }

    public func move(by delta: CGSize) {
        guard delta.width != 0 || delta.height != 0 else { return }

        willMutate()
        let countBefore = _points.count
        for i in 0..<_points.count {
            _points[i].x += delta.width
            _points[i].y += delta.height
        }

        cacheLock.withLock { state in
            var transform = CGAffineTransform(translationX: delta.width, y: delta.height)

            if let inc = state.incrementalState, inc.pointCount == countBefore,
               let translatedCommitted = inc.committedPath.mutableCopy(using: &transform) {
                inc.committedPath = translatedCommitted
                if !inc.committedBounds.isNull {
                    inc.committedBounds = inc.committedBounds.offsetBy(dx: delta.width, dy: delta.height)
                }
                inc.tailSegment = inc.tailSegment?.translated(by: delta)
                if !inc.tailBounds.isNull {
                    inc.tailBounds = inc.tailBounds.offsetBy(dx: delta.width, dy: delta.height)
                }
            } else {
                state.incrementalState = nil
            }

            if let fullPath = state.cachedFullPath, state.cachedFullPathPointCount == countBefore,
               let translatedFull = fullPath.copy(using: &transform) {
                state.cachedFullPath = translatedFull
                if let cachedBounds = state.cachedFullPathBounds, !cachedBounds.isNull {
                    state.cachedFullPathBounds = cachedBounds.offsetBy(dx: delta.width, dy: delta.height)
                }
            } else {
                state.cachedFullPath = nil
                state.cachedFullPathBounds = nil
                state.cachedFullPathPointCount = 0
            }

            if let stroked = state.cachedStrokedPath,
               let translatedStroked = stroked.path.copy(using: &transform) {
                state.cachedStrokedPath = StrokedPathCache(
                    strokeWidth: stroked.strokeWidth,
                    path: translatedStroked
                )
            } else {
                state.cachedStrokedPath = nil
            }
        }
        didMutate()
    }

    public func copy() -> any AnnotationObject {
        let snapshotPoints = points
        let snapshot: (path: CGPath, bounds: CGRect)? = cacheLock.withLockUnchecked { state in
            guard let fullPath = state.cachedFullPath,
                  let fullBounds = state.cachedFullPathBounds,
                  state.cachedFullPathPointCount == snapshotPoints.count else {
                return nil
            }
            return (fullPath, fullBounds)
        }
        let copied = FreehandObject(points: snapshotPoints, style: style)
        if let snapshot {
            copied.seedImmutablePathCache(
                path: snapshot.path,
                pathBounds: snapshot.bounds,
                pointCount: snapshotPoints.count
            )
        }
        return copied
    }

    // MARK: - Private Incremental Path Helpers

    private func seedImmutablePathCache(path: CGPath, pathBounds: CGRect, pointCount: Int) {
        cacheLock.withLockUnchecked { state in
            state.cachedFullPath = path
            state.cachedFullPathBounds = pathBounds
            state.cachedFullPathPointCount = pointCount
        }
    }

    private static func ensureIncrementalStateLocked(
        for points: [CGPoint],
        state: inout PathCacheState
    ) -> IncrementalPathState {
        if let existing = state.incrementalState, existing.pointCount == points.count {
            return existing
        }
        let built = buildIncrementalState(from: points)
        state.incrementalState = built
        return built
    }

    private static func smoothPathLocked(
        for points: [CGPoint],
        state: inout PathCacheState
    ) -> CGPath {
        if let full = state.cachedFullPath, state.cachedFullPathPointCount == points.count {
            return full
        }
        let inc = ensureIncrementalStateLocked(for: points, state: &state)
        let mutable = inc.committedPath.mutableCopy() ?? CGMutablePath()
        switch inc.tailSegment {
        case let .line(_, to):
            mutable.addLine(to: to)
        case let .cubic(_, segment):
            mutable.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
        case nil:
            break
        }
        let immutable = mutable.copy() ?? mutable
        state.cachedFullPath = immutable
        state.cachedFullPathBounds = inc.totalPathBounds
        state.cachedFullPathPointCount = points.count
        return immutable
    }

    private static func buildIncrementalState(from points: [CGPoint]) -> IncrementalPathState {
        let committedPath = CGMutablePath()
        let count = points.count
        guard count > 0 else {
            return IncrementalPathState(
                committedPath: committedPath,
                committedBounds: .null,
                tailSegment: nil,
                tailBounds: .null,
                pointCount: 0
            )
        }

        committedPath.move(to: points[0])
        if count == 1 {
            return IncrementalPathState(
                committedPath: committedPath,
                committedBounds: CGRect(origin: points[0], size: .zero),
                tailSegment: nil,
                tailBounds: .null,
                pointCount: 1
            )
        }

        if count == 2 {
            return IncrementalPathState(
                committedPath: committedPath,
                committedBounds: CGRect(origin: points[0], size: .zero),
                tailSegment: .line(from: points[0], to: points[1]),
                tailBounds: lineBounds(from: points[0], to: points[1]),
                pointCount: 2
            )
        }

        var minX = points[0].x
        var maxX = points[0].x
        var minY = points[0].y
        var maxY = points[0].y
        for i in 1..<(count - 1) {
            let segment = BezierSmoothing.cubicSegment(in: points, at: i)
            committedPath.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
            let sb = BezierSmoothing.segmentBounds(from: points[i - 1], segment: segment)
            if sb.minX < minX { minX = sb.minX }
            if sb.maxX > maxX { maxX = sb.maxX }
            if sb.minY < minY { minY = sb.minY }
            if sb.maxY > maxY { maxY = sb.maxY }
        }
        let committedBounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let tail = BezierSmoothing.cubicSegment(in: points, at: count - 1)
        return IncrementalPathState(
            committedPath: committedPath,
            committedBounds: committedBounds,
            tailSegment: .cubic(from: points[count - 2], segment: tail),
            tailBounds: BezierSmoothing.segmentBounds(from: points[count - 2], segment: tail),
            pointCount: count
        )
    }

    private static func appendLatestPoint(in points: [CGPoint], to state: IncrementalPathState) -> CGRect {
        let previousTailBounds = state.tailBounds
        let count = points.count

        if count == 1 {
            state.committedPath.move(to: points[0])
            state.committedBounds = CGRect(origin: points[0], size: .zero)
            state.tailSegment = nil
            state.tailBounds = .null
            state.pointCount = 1
            return state.committedBounds
        }

        if count == 2 {
            let tailBounds = lineBounds(from: points[0], to: points[1])
            state.tailSegment = .line(from: points[0], to: points[1])
            state.tailBounds = tailBounds
            state.pointCount = 2
            return previousTailBounds.union(tailBounds)
        }

        let finalized = BezierSmoothing.cubicSegment(in: points, at: count - 2)
        state.committedPath.addCurve(to: finalized.end, control1: finalized.control1, control2: finalized.control2)
        let finalizedBounds = BezierSmoothing.segmentBounds(from: points[count - 3], segment: finalized)
        state.committedBounds = state.committedBounds.union(finalizedBounds)

        let tail = BezierSmoothing.cubicSegment(in: points, at: count - 1)
        let tailBounds = BezierSmoothing.segmentBounds(from: points[count - 2], segment: tail)
        state.tailSegment = .cubic(from: points[count - 2], segment: tail)
        state.tailBounds = tailBounds
        state.pointCount = count

        return previousTailBounds.union(finalizedBounds).union(tailBounds)
    }

    @inline(__always)
    private static func lineBounds(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }
}
