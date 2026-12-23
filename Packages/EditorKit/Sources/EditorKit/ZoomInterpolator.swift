// Packages/EditorKit/Sources/EditorKit/ZoomInterpolator.swift

import CoreGraphics
import Foundation

/// Computes the zoom transform (scale + translation) at any timestamp based on
/// active zoom segments and cursor position.
public struct ZoomInterpolator: Sendable {

    // MARK: - Constants

    /// Upper bound for each zoom-in / zoom-out ramp; short segments use half their length.
    static let rampDuration: TimeInterval = 0.40
    /// A segment starting within this long after the previous one ends is treated as back-to-back.
    private static let adjacencyTolerance: TimeInterval = 0.05
    /// Upper bound for the normalized edge dead-band; scaled down proportionally at higher zoom levels.
    static let maxEdgeSnapRatio: Double = 0.15
    /// No zoom, focused on the centre — the state ramps start from and return to.
    private static let unzoomed = FrameTransform(scale: 1, translateX: 0.5, translateY: 0.5)

    /// Cache key for reusing `CursorFollowPath` across zoom-level edits that do not change
    /// a segment's timing, crop rectangle, or underlying cursor timeline.
    public struct FollowPathCacheKey: Hashable, Sendable {
        public let segmentID: UUID
        public let startTime: TimeInterval
        public let endTime: TimeInterval
        public let cropRect: NormalizedRect?
        public let cursorTimelineRevision: Int

        public init(
            segmentID: UUID,
            startTime: TimeInterval,
            endTime: TimeInterval,
            cropRect: NormalizedRect?,
            cursorTimelineRevision: Int
        ) {
            self.segmentID = segmentID
            self.startTime = startTime
            self.endTime = endTime
            self.cropRect = cropRect
            self.cursorTimelineRevision = cursorTimelineRevision
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(segmentID)
            hasher.combine(startTime)
            hasher.combine(endTime)
            if let cropRect {
                hasher.combine(true)
                hasher.combine(cropRect.x)
                hasher.combine(cropRect.y)
                hasher.combine(cropRect.width)
                hasher.combine(cropRect.height)
            } else {
                hasher.combine(false)
            }
            hasher.combine(cursorTimelineRevision)
        }
    }

    // MARK: - Stored Properties

    /// Zoom segments sorted by startTime (ascending).
    private let segments: [ZoomSegment]
    /// Source frame size used to initialize the interpolator.
    private let frameSize: CGSize
    /// Active normalized crop rectangle in which follow-cursor coordinates are evaluated.
    public let cropRect: NormalizedRect?
    /// Camera paths for follow-cursor segments, aligned with `segments`.
    private let followPaths: [CursorFollowPath?]

    // MARK: - Init

    /// - Parameters:
    ///   - segments: Zoom segments to interpolate.
    ///   - frameSize: Source video dimensions.
    ///   - cursorTimeline: When given, follow-cursor segments hold on
    ///     places where the cursor settles instead of chasing it every frame.
    ///   - cropRect: Optional normalized crop rectangle; when active, follow-cursor
    ///     focus coordinates are mapped into cropped `[0, 1]²` space before clamping.
    public init(
        segments: [ZoomSegment],
        frameSize: CGSize,
        cursorTimeline: SmoothedCursorTimeline? = nil,
        cropRect: NormalizedRect? = nil
    ) {
        let resolved = Self.resolvingOverlaps(segments)
        let resolvedCrop = CursorFollowPath.effectiveCropRect(cropRect)
        self.segments = resolved
        self.frameSize = frameSize
        self.cropRect = resolvedCrop
        self.followPaths = resolved.map { segment in
            guard case .followCursor = segment.focusMode, let cursorTimeline else { return nil }
            return CursorFollowPath(
                timeline: cursorTimeline,
                from: segment.startTime,
                to: segment.endTime,
                cropRect: resolvedCrop
            )
        }
    }

    /// Initializes a `ZoomInterpolator` while reusing cached `CursorFollowPath` instances
    /// keyed by `(segmentID, startTime, endTime, cropRect, cursorTimelineRevision)`.
    ///
    /// Changing `zoomLevel` alone hits the cache in O(1) without re-sampling cursor waypoints.
    public init(
        segments: [ZoomSegment],
        frameSize: CGSize,
        cursorTimeline: SmoothedCursorTimeline?,
        cropRect: NormalizedRect? = nil,
        cursorTimelineRevision: Int,
        followPathCache: inout [FollowPathCacheKey: CursorFollowPath]
    ) {
        let resolved = Self.resolvingOverlaps(segments)
        let resolvedCrop = CursorFollowPath.effectiveCropRect(cropRect)
        self.segments = resolved
        self.frameSize = frameSize
        self.cropRect = resolvedCrop

        guard let cursorTimeline else {
            self.followPaths = Array(repeating: nil, count: resolved.count)
            followPathCache.removeAll(keepingCapacity: true)
            return
        }

        var nextCache: [FollowPathCacheKey: CursorFollowPath] = [:]
        nextCache.reserveCapacity(resolved.count)
        self.followPaths = resolved.map { segment in
            guard case .followCursor = segment.focusMode else { return nil }
            let key = FollowPathCacheKey(
                segmentID: segment.id,
                startTime: segment.startTime,
                endTime: segment.endTime,
                cropRect: resolvedCrop,
                cursorTimelineRevision: cursorTimelineRevision
            )
            if let cached = followPathCache[key] {
                nextCache[key] = cached
                return cached
            }
            let built = CursorFollowPath(
                timeline: cursorTimeline,
                from: segment.startTime,
                to: segment.endTime,
                cropRect: resolvedCrop
            )
            nextCache[key] = built
            return built
        }
        followPathCache = nextCache
    }

    /// Returns a `ZoomInterpolator` configured for `cropRect`, reusing `self` when the
    /// effective crop rectangle already matches.
    public func withCropRect(
        _ cropRect: NormalizedRect?,
        cursorTimeline: SmoothedCursorTimeline? = nil
    ) -> ZoomInterpolator {
        let resolvedCrop = CursorFollowPath.effectiveCropRect(cropRect)
        if self.cropRect == resolvedCrop {
            return self
        }
        return ZoomInterpolator(
            segments: segments,
            frameSize: frameSize,
            cursorTimeline: cursorTimeline,
            cropRect: resolvedCrop
        )
    }

    // MARK: - Public API

    /// Computes the `FrameTransform` at the given `time`.
    ///
    /// Both ramps happen inside the segment. Back-to-back segments move
    /// straight from one zoom to the next without returning to 1×, and a
    /// segment starting at the very beginning starts fully zoomed.
    ///
    /// - Parameters:
    ///   - time: The playback timestamp in seconds.
    ///   - cursorPosition: Normalized cursor position (0–1 each axis).
    ///                     Used only when the segment's focus mode is `.followCursor`.
    /// - Returns: The appropriate `FrameTransform`, or `.identity` when no zoom is active.
    public func transform(
        at time: TimeInterval,
        cursorPosition: (x: Double, y: Double)?
    ) -> FrameTransform {
        guard let index = activeSegmentIndex(at: time) else {
            return .identity
        }
        let segment = segments[index]
        let ramp = min(Self.rampDuration, (segment.endTime - segment.startTime) / 2)
        let target = fullTransform(ofSegmentAt: index, time: time, cursorPosition: cursorPosition)

        let followsPrevious = index > 0 && connects(index - 1)
        let hasNext = connects(index)

        if ramp > 0, time < segment.startTime + ramp, followsPrevious || segment.startTime > 0 {
            let from = followsPrevious
                ? fullTransform(ofSegmentAt: index - 1, time: time, cursorPosition: cursorPosition)
                : Self.unzoomed
            return blend(from: from, to: target, progress: EditorEasing.easeInOutCubic((time - segment.startTime) / ramp))
        }
        if ramp > 0, !hasNext, time > segment.endTime - ramp {
            return blend(from: target, to: Self.unzoomed, progress: EditorEasing.easeInOutCubic((time - (segment.endTime - ramp)) / ramp))
        }
        return target
    }

    private func activeSegmentIndex(at time: TimeInterval) -> Int? {
        guard !segments.isEmpty, segments[0].startTime <= time else { return nil }
        var lo = 0
        var hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segments[mid].startTime <= time {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return time < effectiveEnd(ofSegmentAt: lo) ? lo : nil
    }

    // MARK: - Internal Helpers

    /// Where segments overlap, the later-starting one wins: earlier segments are
    /// cut into the parts before and after it. The result is sorted and disjoint.
    static func resolvingOverlaps(_ segments: [ZoomSegment]) -> [ZoomSegment] {
        guard segments.count > 1 else { return segments }

        var isSorted = true
        for i in 1..<segments.count where segments[i].startTime < segments[i - 1].startTime {
            isSorted = false
            break
        }
        let sorted = isSorted ? segments : segments.sorted { $0.startTime < $1.startTime }

        var resolved: [ZoomSegment] = []
        resolved.reserveCapacity(sorted.count)

        for segment in sorted {
            // O(1) fast path: disjoint tail append (most common case).
            if resolved.isEmpty || resolved[resolved.count - 1].endTime <= segment.startTime {
                resolved.append(segment)
                continue
            }

            // Degenerate inverted segment fallback preserves exact legacy behavior.
            if segment.endTime < segment.startTime {
                var nextResolved: [ZoomSegment] = []
                nextResolved.reserveCapacity(resolved.count + 2)
                for earlier in resolved {
                    if earlier.endTime <= segment.startTime || segment.endTime <= earlier.startTime {
                        nextResolved.append(earlier)
                        continue
                    }
                    if earlier.startTime < segment.startTime {
                        var before = earlier
                        before.endTime = segment.startTime
                        nextResolved.append(before)
                    }
                    if segment.endTime < earlier.endTime {
                        var after = earlier
                        after.startTime = segment.endTime
                        nextResolved.append(after)
                    }
                }
                nextResolved.append(segment)
                nextResolved.sort { $0.startTime < $1.startTime }
                resolved = nextResolved
                continue
            }

            // `resolved` is sorted and disjoint (both `startTime` and `endTime` are non-decreasing).
            // Binary search for the first segment with `endTime > segment.startTime`.
            var lo = 0
            var hi = resolved.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if resolved[mid].endTime <= segment.startTime {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            let firstOverlap = lo

            // Binary search for the first segment at or after `firstOverlap` with `startTime >= segment.endTime`.
            var lo2 = firstOverlap
            var hi2 = resolved.count
            while lo2 < hi2 {
                let mid = lo2 + (hi2 - lo2) / 2
                if resolved[mid].startTime < segment.endTime {
                    lo2 = mid + 1
                } else {
                    hi2 = mid
                }
            }
            let firstAfter = lo2

            var replacement: [ZoomSegment] = []
            replacement.reserveCapacity(3)

            if firstOverlap < firstAfter {
                let firstSeg = resolved[firstOverlap]
                if firstSeg.startTime < segment.startTime {
                    var before = firstSeg
                    before.endTime = segment.startTime
                    replacement.append(before)
                }
                replacement.append(segment)
                let lastSeg = resolved[firstAfter - 1]
                if segment.endTime < lastSeg.endTime {
                    var after = lastSeg
                    after.startTime = segment.endTime
                    replacement.append(after)
                }
                resolved.replaceSubrange(firstOverlap..<firstAfter, with: replacement)
            } else {
                resolved.insert(segment, at: firstOverlap)
            }
        }
        return resolved
    }

    /// Whether the segment after `index` starts right when (or just after) the one at `index` ends.
    private func connects(_ index: Int) -> Bool {
        index + 1 < segments.count
            && segments[index + 1].startTime <= segments[index].endTime + Self.adjacencyTolerance
    }

    /// A connected segment stays in charge until the next one starts, so tiny gaps don't flash to 1×.
    private func effectiveEnd(ofSegmentAt index: Int) -> TimeInterval {
        connects(index) ? max(segments[index].endTime, segments[index + 1].startTime) : segments[index].endTime
    }

    private func fullTransform(
        ofSegmentAt index: Int,
        time: TimeInterval,
        cursorPosition: (x: Double, y: Double)?
    ) -> FrameTransform {
        let segment = segments[index]
        let rawFocus: (x: Double, y: Double)
        switch segment.focusMode {
        case .followCursor:
            if let path = followPaths[index] {
                rawFocus = path.position(at: time)
            } else if let cursorPosition {
                rawFocus = CursorFollowPath.mapToCroppedSpace(cursorPosition, cropRect: cropRect)
            } else {
                rawFocus = (x: 0.5, y: 0.5)
            }
        case .manual(let x, let y):
            rawFocus = (x: x, y: y)
        }
        // translateX/Y carry the normalized focus point (0-1) so the compositor
        // can build the correct scale-around-focus affine transform.
        let focus = edgeSnap(cursor: rawFocus, zoomLevel: segment.zoomLevel)
        return FrameTransform(scale: segment.zoomLevel, translateX: focus.x, translateY: focus.y)
    }

    /// Interpolates scale and focus together, keeping the viewport inside the frame.
    private func blend(from: FrameTransform, to: FrameTransform, progress: Double) -> FrameTransform {
        let scale = from.scale + (to.scale - from.scale) * progress
        let half = 0.5 / scale
        func clamp(_ v: Double) -> Double { min(max(v, half), 1 - half) }
        return FrameTransform(
            scale: scale,
            translateX: clamp(from.translateX + (to.translateX - from.translateX) * progress),
            translateY: clamp(from.translateY + (to.translateY - from.translateY) * progress)
        )
    }

    /// Clamps a normalized focus coordinate so the zoomed viewport stays within
    /// the frame boundaries, using a linear snap near the edges.
    ///
    /// - Parameters:
    ///   - cursor: Normalized position (each axis in 0–1 range).
    ///   - zoomLevel: Effective scale factor (≥ 1).
    /// - Returns: Clamped/remapped focus point.
    func edgeSnap(cursor: (x: Double, y: Double), zoomLevel: Double) -> (x: Double, y: Double) {
        let snappedX = edgeSnapAxis(value: cursor.x, zoomLevel: zoomLevel)
        let snappedY = edgeSnapAxis(value: cursor.y, zoomLevel: zoomLevel)
        return (x: snappedX, y: snappedY)
    }

    // MARK: - Private Helpers

    private func edgeSnapAxis(value: Double, zoomLevel: Double) -> Double {
        let viewportHalf = 0.5 / zoomLevel
        let snapRatio = min(Self.maxEdgeSnapRatio, viewportHalf * 0.5)

        if value <= snapRatio {
            return viewportHalf
        } else if value >= 1.0 - snapRatio {
            return 1.0 - viewportHalf
        } else {
            // Linear remap from [snapRatio, 1-snapRatio] → [viewportHalf, 1-viewportHalf]
            let t = (value - snapRatio) / (1.0 - 2.0 * snapRatio)
            return viewportHalf + t * (1.0 - 2.0 * viewportHalf)
        }
    }
}

enum EditorEasing {
    /// Slow start and slow finish.
    static func easeInOutCubic(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        if t < 0.5 {
            return 4 * t * t * t
        }
        let u = -2 * t + 2
        return 1 - (u * u * u) * 0.5
    }

    /// Immediate responsive start with smooth deceleration into the target.
    static func easeOutCubic(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        let inv = 1 - t
        return 1 - inv * inv * inv
    }
}
