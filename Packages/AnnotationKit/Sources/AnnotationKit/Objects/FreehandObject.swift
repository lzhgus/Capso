import Foundation
import CoreGraphics

public final class FreehandObject: AnnotationObject, @unchecked Sendable {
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

    public let id = ObjectID()
    public var style: StrokeStyle {
        didSet {
            if style.lineWidth != oldValue.lineWidth {
                cacheLock.withLock {
                    _cachedStrokedPath = nil
                }
            }
        }
    }
    public var points: [CGPoint] {
        didSet {
            if !isPerformingInternalPointMutation {
                invalidateCache()
            }
        }
    }

    private let cacheLock = NSLock()
    private var isPerformingInternalPointMutation = false
    private var _incrementalState: IncrementalPathState?
    private var _cachedFullPath: CGPath?
    private var _cachedFullPathBounds: CGRect?
    private var _cachedFullPathPointCount: Int = 0
    private var _cachedStrokedPath: StrokedPathCache?

    public init(points: [CGPoint] = [], style: StrokeStyle = StrokeStyle()) {
        self.points = points
        self.style = style
    }

    /// Appends `point` when it is at least `minimumDistance` away from the
    /// previous point (or always when `points` is empty or `minimumDistance <= 0`).
    /// Updates the smoothed path incrementally in O(1) per point.
    @discardableResult
    public func addPoint(
        _ point: CGPoint,
        minimumDistance: CGFloat = FreehandObject.defaultMinimumPointDistance
    ) -> Bool {
        addPointReturningDirtyRect(point, minimumDistance: minimumDistance) != nil
    }

    /// Appends `point` with distance decimation and returns the affected
    /// image-coordinate dirty rectangle (already padded for stroke width),
    /// or `nil` when the point was decimated.
    public func addPointReturningDirtyRect(
        _ point: CGPoint,
        minimumDistance: CGFloat = FreehandObject.defaultMinimumPointDistance
    ) -> CGRect? {
        if let last = points.last, minimumDistance > 0 {
            let dx = point.x - last.x
            let dy = point.y - last.y
            if dx * dx + dy * dy < minimumDistance * minimumDistance {
                return nil
            }
        }

        let countBeforeAppend = points.count
        isPerformingInternalPointMutation = true
        points.append(point)
        isPerformingInternalPointMutation = false
        let padding = max(style.lineWidth, 1)

        let changedPathBounds: CGRect = cacheLock.withLock {
            let dirtyPathRect: CGRect
            if let existing = _incrementalState, existing.pointCount == countBeforeAppend {
                dirtyPathRect = Self.appendLatestPoint(in: points, to: existing)
            } else {
                let rebuilt = Self.buildIncrementalState(from: points)
                _incrementalState = rebuilt
                dirtyPathRect = rebuilt.totalPathBounds
            }

            _cachedFullPath = nil
            _cachedFullPathBounds = nil
            _cachedFullPathPointCount = 0
            _cachedStrokedPath = nil
            return dirtyPathRect
        }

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
        let count = min(points.count, originalPoints.count)
        guard count > 0 else { return }
        let scaleX = targetBounds.width / originalBounds.width
        let scaleY = targetBounds.height / originalBounds.height

        isPerformingInternalPointMutation = true
        for i in 0..<count {
            points[i] = CGPoint(
                x: targetBounds.origin.x + (originalPoints[i].x - originalBounds.origin.x) * scaleX,
                y: targetBounds.origin.y + (originalPoints[i].y - originalBounds.origin.y) * scaleY
            )
        }
        isPerformingInternalPointMutation = false
        invalidateCache()
    }

    /// Invalidate cached smoothed path and hit-test stroked path after external point mutations.
    public func invalidateCache() {
        cacheLock.withLock {
            _incrementalState = nil
            _cachedFullPath = nil
            _cachedFullPathBounds = nil
            _cachedFullPathPointCount = 0
            _cachedStrokedPath = nil
        }
    }

    internal var smoothPath: CGPath {
        let snapshotPoints = points
        return cacheLock.withLock {
            smoothPathLocked(for: snapshotPoints)
        }
    }

    internal var cachedStrokedPathRef: CGPath? {
        cacheLock.withLock { _cachedStrokedPath?.path }
    }

    public var bounds: CGRect {
        let snapshotPoints = points
        let lineWidth = style.lineWidth
        let pathBounds: CGRect = cacheLock.withLock {
            if let cachedBounds = _cachedFullPathBounds, _cachedFullPathPointCount == snapshotPoints.count {
                return cachedBounds
            }
            let state = ensureIncrementalStateLocked(for: snapshotPoints)
            return state.totalPathBounds
        }
        return pathBounds.insetBy(dx: -lineWidth, dy: -lineWidth)
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        guard bounds.insetBy(dx: -threshold, dy: -threshold).contains(point) else { return false }
        let snapshotPoints = points
        let strokeWidth = style.lineWidth + threshold * 2
        let strokedPath: CGPath = cacheLock.withLock {
            if let cached = _cachedStrokedPath,
               cached.strokeWidth == strokeWidth,
               (_cachedFullPathPointCount == snapshotPoints.count || _incrementalState?.pointCount == snapshotPoints.count) {
                return cached.path
            }
            let basePath = smoothPathLocked(for: snapshotPoints)
            let stroked = basePath.copy(
                strokingWithWidth: strokeWidth,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 0
            )
            _cachedStrokedPath = StrokedPathCache(strokeWidth: strokeWidth, path: stroked)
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

        cacheLock.withLock {
            if let fullPath = _cachedFullPath, _cachedFullPathPointCount == snapshotPoints.count {
                ctx.addPath(fullPath)
            } else {
                let state = ensureIncrementalStateLocked(for: snapshotPoints)
                ctx.addPath(state.committedPath)
                switch state.tailSegment {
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

        let countBefore = points.count
        isPerformingInternalPointMutation = true
        for i in 0..<points.count {
            points[i].x += delta.width
            points[i].y += delta.height
        }
        isPerformingInternalPointMutation = false

        cacheLock.withLock {
            var transform = CGAffineTransform(translationX: delta.width, y: delta.height)

            if let state = _incrementalState, state.pointCount == countBefore,
               let translatedCommitted = state.committedPath.mutableCopy(using: &transform) {
                state.committedPath = translatedCommitted
                if !state.committedBounds.isNull {
                    state.committedBounds = state.committedBounds.offsetBy(dx: delta.width, dy: delta.height)
                }
                state.tailSegment = state.tailSegment?.translated(by: delta)
                if !state.tailBounds.isNull {
                    state.tailBounds = state.tailBounds.offsetBy(dx: delta.width, dy: delta.height)
                }
            } else {
                _incrementalState = nil
            }

            if let fullPath = _cachedFullPath, _cachedFullPathPointCount == countBefore,
               let translatedFull = fullPath.copy(using: &transform) {
                _cachedFullPath = translatedFull
                if let cachedBounds = _cachedFullPathBounds, !cachedBounds.isNull {
                    _cachedFullPathBounds = cachedBounds.offsetBy(dx: delta.width, dy: delta.height)
                }
            } else {
                _cachedFullPath = nil
                _cachedFullPathBounds = nil
                _cachedFullPathPointCount = 0
            }

            if let stroked = _cachedStrokedPath,
               let translatedStroked = stroked.path.copy(using: &transform) {
                _cachedStrokedPath = StrokedPathCache(
                    strokeWidth: stroked.strokeWidth,
                    path: translatedStroked
                )
            } else {
                _cachedStrokedPath = nil
            }
        }
    }

    public func copy() -> any AnnotationObject {
        let snapshotPoints = points
        let snapshot: (path: CGPath, bounds: CGRect)? = cacheLock.withLock {
            guard let fullPath = _cachedFullPath,
                  let fullBounds = _cachedFullPathBounds,
                  _cachedFullPathPointCount == snapshotPoints.count else {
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
        cacheLock.withLock {
            _cachedFullPath = path
            _cachedFullPathBounds = pathBounds
            _cachedFullPathPointCount = pointCount
        }
    }

    private func ensureIncrementalStateLocked(for points: [CGPoint]) -> IncrementalPathState {
        if let existing = _incrementalState, existing.pointCount == points.count {
            return existing
        }
        let built = Self.buildIncrementalState(from: points)
        _incrementalState = built
        return built
    }

    private func smoothPathLocked(for points: [CGPoint]) -> CGPath {
        if let full = _cachedFullPath, _cachedFullPathPointCount == points.count {
            return full
        }
        let state = ensureIncrementalStateLocked(for: points)
        let mutable = state.committedPath.mutableCopy() ?? CGMutablePath()
        switch state.tailSegment {
        case let .line(_, to):
            mutable.addLine(to: to)
        case let .cubic(_, segment):
            mutable.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
        case nil:
            break
        }
        let immutable = mutable.copy() ?? mutable
        _cachedFullPath = immutable
        _cachedFullPathBounds = state.totalPathBounds
        _cachedFullPathPointCount = points.count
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

        for i in 1..<(count - 1) {
            let segment = BezierSmoothing.cubicSegment(in: points, at: i)
            committedPath.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
        }
        let tail = BezierSmoothing.cubicSegment(in: points, at: count - 1)
        return IncrementalPathState(
            committedPath: committedPath,
            committedBounds: committedPath.boundingBoxOfPath,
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
