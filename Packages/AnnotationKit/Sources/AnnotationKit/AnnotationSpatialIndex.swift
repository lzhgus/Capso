// Packages/AnnotationKit/Sources/AnnotationKit/AnnotationSpatialIndex.swift
import CoreGraphics
import Foundation
import Synchronization

/// Internal protocol adopted by all built-in `AnnotationObject` classes so
/// `AnnotationDocument` can validate its spatial index in O(1) and capture
/// copy-on-write before-mutation snapshots for delta undo without scanning all objects.
internal protocol TrackedAnnotationObject: AnnotationObject {
    var spatialTag: UInt64 { get }
    var mutationRevision: UInt64 { get }
    var lastCapturedDragSessionID: UInt64 { get set }
}

/// Lock-free global mutation revision tracker and `@MainActor` drag-session dispatcher.
internal enum AnnotationMutationTracker {
    private static let globalRevision = Atomic<UInt64>(0)
    private static let lastMutatedTagStorage = Atomic<UInt64>(0)
    private static let nextTag = Atomic<UInt64>(1)
    private static let nextDragSession = Atomic<UInt64>(1)
    private static let activeDragCount = Atomic<Int>(0)

    @MainActor
    private final class WeakDocumentObserver {
        weak var document: AnnotationDocument?
        init(_ document: AnnotationDocument) {
            self.document = document
        }
    }

    @MainActor
    private static var dragObservers: [WeakDocumentObserver] = []

    @inline(__always)
    static func allocateTag() -> UInt64 {
        nextTag.wrappingAdd(1, ordering: .relaxed).oldValue
    }

    @inline(__always)
    static func allocateDragSessionID() -> UInt64 {
        nextDragSession.wrappingAdd(1, ordering: .relaxed).oldValue
    }

    @inline(__always)
    static var currentRevision: UInt64 {
        globalRevision.load(ordering: .relaxed)
    }

    @inline(__always)
    static var lastMutatedTag: UInt64 {
        lastMutatedTagStorage.load(ordering: .relaxed)
    }

    @inline(__always)
    static func didMutate(tag: UInt64) {
        lastMutatedTagStorage.store(tag, ordering: .relaxed)
        globalRevision.wrappingAdd(1, ordering: .relaxed)
    }

    @inline(__always)
    static func willMutate(_ object: any TrackedAnnotationObject) {
        guard activeDragCount.load(ordering: .relaxed) > 0 else { return }
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            dispatchWillMutateOnMain(object)
        }
    }

    @MainActor
    private static func dispatchWillMutateOnMain(_ object: any TrackedAnnotationObject) {
        if dragObservers.count == 1, let doc = dragObservers[0].document {
            if let sessionID = doc.activeDragSessionID {
                if object.lastCapturedDragSessionID == sessionID {
                    return
                }
                doc.captureBeforeMutationIfOwned(object, sessionID: sessionID)
                return
            }
        }
        var needsCompact = false
        for box in dragObservers {
            guard let doc = box.document else {
                needsCompact = true
                continue
            }
            if let sessionID = doc.activeDragSessionID {
                doc.captureBeforeMutationIfOwned(object, sessionID: sessionID)
            }
        }
        if needsCompact {
            compactObservers()
        }
    }

    @MainActor
    static func registerActiveDrag(for document: AnnotationDocument) {
        if dragObservers.contains(where: { $0.document === document }) {
            return
        }
        dragObservers.append(WeakDocumentObserver(document))
        activeDragCount.store(dragObservers.count, ordering: .relaxed)
    }

    @MainActor
    static func unregisterActiveDrag(for document: AnnotationDocument) {
        dragObservers.removeAll { $0.document === nil || $0.document === document }
        activeDragCount.store(dragObservers.count, ordering: .relaxed)
    }

    @MainActor
    private static func compactObservers() {
        dragObservers.removeAll { $0.document === nil }
        activeDragCount.store(dragObservers.count, ordering: .relaxed)
    }
}

/// Lazy-validated, zero-stale-bounds flat CSR spatial grid index for `AnnotationDocument`.
///
/// Tracks `(bounds, hitEnvelope, zIndex)` in cache-friendly flat arrays with:
/// - O(1) validation when no built-in object mutated (`globalRevision` check)
/// - O(1) single-object incremental update during live move/resize drags
/// - Exact top-most z-order `objectAt(point:threshold:)` with zero per-query allocations
/// - Exact bottom-to-top z-order `objectsIntersecting(_:)`
@MainActor
internal final class AnnotationSpatialIndex {
    private static let minCountForGrid = 16
    private static let baseCellSize: CGFloat = 128
    private static let maxGridDimension = 128
    private static let maxCellsPerObject = 32
    private static let maxDynamicOverlayCount = 32
    /// Eccentric `EllipseObject`s (aspect > 2:1) have hit envelopes pre-expanded
    /// for thresholds up to this value; larger thresholds also scan `eccentricEllipseIndices`.
    private static let eccentricEllipseIndexedThreshold: CGFloat = 16
    private static let maxReasonableGridSpan: CGFloat = 200_000

    // CSR flat grid storage
    private var cellOffsets: [Int] = []
    private var cellEntries: [Int] = []
    private var cols = 0
    private var rows = 0
    private var gridMinX: CGFloat = 0
    private var gridMinY: CGFloat = 0
    private var gridMaxX: CGFloat = 0
    private var gridMaxY: CGFloat = 0
    private var invCellSize: CGFloat = 1.0 / 128.0

    // Per-object flat parallel arrays (indexed by zIndex = 0..<objects.count)
    private var entryBounds: [CGRect] = []
    private var entryHitBounds: [CGRect] = []
    private var entryCellRanges: [CellRange] = []
    private var entryRevisions: [UInt64] = []
    private var entryTags: [UInt64] = []
    private var indexByTag: [UInt64: Int] = [:]

    // Overflow & incremental overlay lists (kept sorted ascending by zIndex)
    private var overflowIndices: [Int] = []
    private var dynamicIndices: [Int] = []
    private var eccentricEllipseIndices: [Int] = []
    private var customObjectIndices: [Int] = []

    // Stamp-based O(1) deduplication (zero per-query heap allocations)
    private var visitStamp: [UInt32] = []
    private var currentStamp: UInt32 = 0
    private var matchedIndicesScratch: [Int] = []

    // Version & validation state
    private var needsFullRebuild = true
    private var validatedObjectsVersion: UInt64 = 0
    private var validatedGlobalRevision: UInt64 = 0
    private var cachedMaxRenderOutset: CGFloat = 12

    private struct CellRange: Equatable {
        let c0: Int
        let c1: Int
        let r0: Int
        let r1: Int
        static let overflow = CellRange(c0: -1, c1: -1, r0: -1, r1: -1)
    }

    // MARK: - Invalidation Hooks

    func invalidateAll() {
        needsFullRebuild = true
    }

    /// Incrementally tracks a newly appended object without forcing a full CSR rebuild
    /// when the grid is already built and the dynamic overlay stays small.
    func noteAppended(
        _ object: any AnnotationObject,
        at index: Int,
        objectsVersion: UInt64
    ) {
        guard !needsFullRebuild else { return }
        guard index == entryBounds.count else {
            needsFullRebuild = true
            return
        }
        if dynamicIndices.count >= Self.maxDynamicOverlayCount {
            needsFullRebuild = true
            return
        }

        let bounds = object.bounds
        let (hitBounds, isEccentric) = Self.hitEnvelope(for: object, baseBounds: bounds)
        entryBounds.append(bounds)
        entryHitBounds.append(hitBounds)
        entryCellRanges.append(.overflow)
        visitStamp.append(0)

        let outset = Self.renderOutset(for: object)
        if outset > cachedMaxRenderOutset {
            cachedMaxRenderOutset = outset
        }

        if let tracked = object as? any TrackedAnnotationObject {
            entryRevisions.append(tracked.mutationRevision)
            entryTags.append(tracked.spatialTag)
            indexByTag[tracked.spatialTag] = index
            if isEccentric {
                eccentricEllipseIndices.append(index)
            }
            dynamicIndices.append(index)
        } else {
            entryRevisions.append(0)
            entryTags.append(0)
            customObjectIndices.append(index)
        }

        validatedObjectsVersion = objectsVersion
    }

    /// Returns the conservative maximum render outset across all objects in `objects`,
    /// validated against direct in-place mutations.
    func maxRenderOutset(
        for objects: [any AnnotationObject],
        imageSize: CGSize,
        objectsVersion: UInt64
    ) -> CGFloat {
        guard !objects.isEmpty else { return 12 }
        if objects.count < Self.minCountForGrid {
            var best: CGFloat = 12
            for obj in objects {
                let outset = Self.renderOutset(for: obj)
                if outset > best { best = outset }
            }
            return best
        }
        ensureValid(objects: objects, imageSize: imageSize, objectsVersion: objectsVersion)
        return cachedMaxRenderOutset
    }

    // MARK: - Queries

    func objectAt(
        point: CGPoint,
        threshold: CGFloat,
        objects: [any AnnotationObject],
        imageSize: CGSize,
        objectsVersion: UInt64
    ) -> (any AnnotationObject)? {
        let count = objects.count
        guard count > 0 else { return nil }
        guard point.x.isFinite, point.y.isFinite else { return nil }

        if count < Self.minCountForGrid {
            for idx in stride(from: count - 1, through: 0, by: -1) {
                if objects[idx].hitTest(point: point, threshold: threshold) {
                    return objects[idx]
                }
            }
            return nil
        }

        ensureValid(objects: objects, imageSize: imageSize, objectsVersion: objectsVersion)

        let queryPad = max(0, threshold)
        guard queryPad.isFinite else {
            for idx in stride(from: count - 1, through: 0, by: -1) {
                if objects[idx].hitTest(point: point, threshold: threshold) {
                    return objects[idx]
                }
            }
            return nil
        }

        let qMinX = point.x - queryPad
        let qMaxX = point.x + queryPad
        let qMinY = point.y - queryPad
        let qMaxY = point.y + queryPad

        var bestIndex = -1

        // 1. Check CSR grid cells intersecting the query box.
        if cols > 0 && rows > 0 && qMaxX >= gridMinX && qMinX <= gridMaxX && qMaxY >= gridMinY && qMinY <= gridMaxY {
            let c0 = cellCoord(qMinX, origin: gridMinX, invCellSize: invCellSize, limit: cols)
            let c1 = cellCoord(qMaxX, origin: gridMinX, invCellSize: invCellSize, limit: cols)
            let r0 = cellCoord(qMinY, origin: gridMinY, invCellSize: invCellSize, limit: rows)
            let r1 = cellCoord(qMaxY, origin: gridMinY, invCellSize: invCellSize, limit: rows)

            if c0 == c1 && r0 == r1 {
                // Fast single-cell path: zero stamping needed because entries in a cell are unique & sorted ascending.
                let cellIndex = r0 &* cols &+ c0
                let start = cellOffsets[cellIndex]
                let end = cellOffsets[cellIndex &+ 1]
                var pos = end &- 1
                while pos >= start {
                    let idx = cellEntries[pos]
                    if Self.pointNearHitEnvelope(point, envelope: entryHitBounds[idx], pad: queryPad),
                       objects[idx].hitTest(point: point, threshold: threshold) {
                        bestIndex = idx
                        break
                    }
                    pos &-= 1
                }
            } else {
                let stamp = nextVisitStamp(count: count)
                var row = r0
                while row <= r1 {
                    let rowBase = row &* cols
                    var col = c0
                    while col <= c1 {
                        let cellIndex = rowBase &+ col
                        let start = cellOffsets[cellIndex]
                        let end = cellOffsets[cellIndex &+ 1]
                        var pos = end &- 1
                        while pos >= start {
                            let idx = cellEntries[pos]
                            if idx <= bestIndex {
                                break
                            }
                            if visitStamp[idx] != stamp {
                                visitStamp[idx] = stamp
                                if Self.pointNearHitEnvelope(point, envelope: entryHitBounds[idx], pad: queryPad),
                                   objects[idx].hitTest(point: point, threshold: threshold) {
                                    bestIndex = idx
                                    break
                                }
                            }
                            pos &-= 1
                        }
                        col &+= 1
                    }
                    row &+= 1
                }
            }
        }

        // 2. Check overflow, dynamic overlay, custom objects, and (for large threshold) eccentric ellipses.
        checkSortedDescending(overflowIndices, point: point, threshold: threshold, objects: objects, bestIndex: &bestIndex)
        checkSortedDescending(dynamicIndices, point: point, threshold: threshold, objects: objects, bestIndex: &bestIndex)
        checkSortedDescending(customObjectIndices, point: point, threshold: threshold, objects: objects, bestIndex: &bestIndex)
        if queryPad > Self.eccentricEllipseIndexedThreshold && !eccentricEllipseIndices.isEmpty {
            checkSortedDescending(eccentricEllipseIndices, point: point, threshold: threshold, objects: objects, bestIndex: &bestIndex)
        }

        return bestIndex >= 0 ? objects[bestIndex] : nil
    }

    func objectsIntersecting(
        _ rect: CGRect,
        objects: [any AnnotationObject],
        imageSize: CGSize,
        objectsVersion: UInt64
    ) -> [any AnnotationObject] {
        let count = objects.count
        guard count > 0, !rect.isNull, !rect.isEmpty else { return [] }

        if count < Self.minCountForGrid {
            var result: [any AnnotationObject] = []
            for obj in objects where obj.bounds.intersects(rect) {
                result.append(obj)
            }
            return result
        }

        let stdRect = rect.standardized
        guard !rect.isInfinite,
              stdRect.origin.x.isFinite, stdRect.origin.y.isFinite,
              stdRect.size.width.isFinite, stdRect.size.height.isFinite else {
            var result: [any AnnotationObject] = []
            for obj in objects where obj.bounds.intersects(rect) {
                result.append(obj)
            }
            return result
        }

        ensureValid(objects: objects, imageSize: imageSize, objectsVersion: objectsVersion)

        let hasExtras = !overflowIndices.isEmpty || !dynamicIndices.isEmpty || !customObjectIndices.isEmpty

        if cols > 0 && rows > 0
            && stdRect.maxX >= gridMinX && stdRect.minX <= gridMaxX
            && stdRect.maxY >= gridMinY && stdRect.minY <= gridMaxY {
            let c0 = cellCoord(stdRect.minX, origin: gridMinX, invCellSize: invCellSize, limit: cols)
            let c1 = cellCoord(stdRect.maxX, origin: gridMinX, invCellSize: invCellSize, limit: cols)
            let r0 = cellCoord(stdRect.minY, origin: gridMinY, invCellSize: invCellSize, limit: rows)
            let r1 = cellCoord(stdRect.maxY, origin: gridMinY, invCellSize: invCellSize, limit: rows)

            // Fast single-cell path with no extras: already sorted in exact bottom-to-top z-order.
            if c0 == c1 && r0 == r1 && !hasExtras {
                let cellIndex = r0 &* cols &+ c0
                let start = cellOffsets[cellIndex]
                let end = cellOffsets[cellIndex &+ 1]
                var result: [any AnnotationObject] = []
                if end > start {
                    result.reserveCapacity(min(end - start, 32))
                    var pos = start
                    while pos < end {
                        let idx = cellEntries[pos]
                        if entryBounds[idx].intersects(rect) {
                            result.append(objects[idx])
                        }
                        pos &+= 1
                    }
                }
                return result
            }

            let stamp = nextVisitStamp(count: count)
            matchedIndicesScratch.removeAll(keepingCapacity: true)

            var row = r0
            while row <= r1 {
                let rowBase = row &* cols
                var col = c0
                while col <= c1 {
                    let cellIndex = rowBase &+ col
                    let start = cellOffsets[cellIndex]
                    let end = cellOffsets[cellIndex &+ 1]
                    var pos = start
                    while pos < end {
                        let idx = cellEntries[pos]
                        if visitStamp[idx] != stamp {
                            visitStamp[idx] = stamp
                            if entryBounds[idx].intersects(rect) {
                                matchedIndicesScratch.append(idx)
                            }
                        }
                        pos &+= 1
                    }
                    col &+= 1
                }
                row &+= 1
            }

            if hasExtras {
                collectExtrasIntersecting(overflowIndices, rect: rect, stamp: stamp)
                collectExtrasIntersecting(dynamicIndices, rect: rect, stamp: stamp)
                collectCustomIntersecting(customObjectIndices, rect: rect, objects: objects, stamp: stamp)
            }
        } else {
            guard hasExtras else { return [] }
            let stamp = nextVisitStamp(count: count)
            matchedIndicesScratch.removeAll(keepingCapacity: true)
            collectExtrasIntersecting(overflowIndices, rect: rect, stamp: stamp)
            collectExtrasIntersecting(dynamicIndices, rect: rect, stamp: stamp)
            collectCustomIntersecting(customObjectIndices, rect: rect, objects: objects, stamp: stamp)
        }

        if matchedIndicesScratch.isEmpty {
            return []
        }
        if matchedIndicesScratch.count > 1 {
            matchedIndicesScratch.sort()
        }
        var result: [any AnnotationObject] = []
        result.reserveCapacity(matchedIndicesScratch.count)
        for idx in matchedIndicesScratch {
            result.append(objects[idx])
        }
        return result
    }

    // MARK: - Lazy Validation & Rebuild

    private func ensureValid(
        objects: [any AnnotationObject],
        imageSize: CGSize,
        objectsVersion: UInt64
    ) {
        if needsFullRebuild || validatedObjectsVersion != objectsVersion || entryBounds.count != objects.count {
            rebuild(objects: objects, imageSize: imageSize, objectsVersion: objectsVersion)
            return
        }

        let currentGlobal = AnnotationMutationTracker.currentRevision
        if currentGlobal == validatedGlobalRevision {
            return
        }

        // O(1) fast path: check if ALL mutations since last validation belonged to a single object.
        let deltaGlobal = currentGlobal &- validatedGlobalRevision
        let lastTag = AnnotationMutationTracker.lastMutatedTag
        if deltaGlobal > 0, let idx = indexByTag[lastTag], idx < objects.count,
           let tracked = objects[idx] as? any TrackedAnnotationObject {
            let deltaObj = tracked.mutationRevision &- entryRevisions[idx]
            if deltaObj == deltaGlobal {
                updateSingleTrackedObject(tracked, at: idx)
                validatedGlobalRevision = currentGlobal
                if dynamicIndices.count > Self.maxDynamicOverlayCount {
                    rebuild(objects: objects, imageSize: imageSize, objectsVersion: objectsVersion)
                }
                return
            }
        }

        // Multi-object mutation fallback: scan integer revisions (no bounds calculation for unchanged objects).
        var changedCount = 0
        for idx in 0..<objects.count {
            guard let tracked = objects[idx] as? any TrackedAnnotationObject else { continue }
            if tracked.mutationRevision != entryRevisions[idx] {
                updateSingleTrackedObject(tracked, at: idx)
                changedCount += 1
                if changedCount > Self.maxDynamicOverlayCount || dynamicIndices.count > Self.maxDynamicOverlayCount {
                    rebuild(objects: objects, imageSize: imageSize, objectsVersion: objectsVersion)
                    return
                }
            }
        }
        validatedGlobalRevision = currentGlobal
    }

    private func updateSingleTrackedObject(_ tracked: any TrackedAnnotationObject, at index: Int) {
        let newBounds = tracked.bounds
        let (newHitBounds, isEccentric) = Self.hitEnvelope(for: tracked, baseBounds: newBounds)
        entryBounds[index] = newBounds
        entryHitBounds[index] = newHitBounds
        entryRevisions[index] = tracked.mutationRevision

        let outset = Self.renderOutset(for: tracked)
        if outset > cachedMaxRenderOutset {
            cachedMaxRenderOutset = outset
        }

        if isEccentric {
            insertSortedUnique(index, into: &eccentricEllipseIndices)
        }

        let newRange = computeCellRange(for: newHitBounds)
        if newRange != entryCellRanges[index] {
            // Keep CSR untouched during drag; track moved object in sorted dynamic overlay.
            insertSortedUnique(index, into: &dynamicIndices)
        }
    }

    private func rebuild(
        objects: [any AnnotationObject],
        imageSize: CGSize,
        objectsVersion: UInt64
    ) {
        let count = objects.count
        needsFullRebuild = false
        validatedObjectsVersion = objectsVersion
        validatedGlobalRevision = AnnotationMutationTracker.currentRevision

        entryBounds.removeAll(keepingCapacity: true)
        entryHitBounds.removeAll(keepingCapacity: true)
        entryCellRanges.removeAll(keepingCapacity: true)
        entryRevisions.removeAll(keepingCapacity: true)
        entryTags.removeAll(keepingCapacity: true)
        indexByTag.removeAll(keepingCapacity: true)
        overflowIndices.removeAll(keepingCapacity: true)
        dynamicIndices.removeAll(keepingCapacity: true)
        eccentricEllipseIndices.removeAll(keepingCapacity: true)
        customObjectIndices.removeAll(keepingCapacity: true)

        entryBounds.reserveCapacity(count)
        entryHitBounds.reserveCapacity(count)
        entryCellRanges.reserveCapacity(count)
        entryRevisions.reserveCapacity(count)
        entryTags.reserveCapacity(count)
        indexByTag.reserveCapacity(count)

        if visitStamp.count != count {
            visitStamp = [UInt32](repeating: 0, count: count)
            currentStamp = 0
        }

        // 1. Snapshot bounds, envelopes, tags, revisions, and compute world extent.
        var worldMinX: CGFloat = 0
        var worldMinY: CGFloat = 0
        var worldMaxX: CGFloat = max(imageSize.width, 1)
        var worldMaxY: CGFloat = max(imageSize.height, 1)
        var maxOutset: CGFloat = 12

        for idx in 0..<count {
            let obj = objects[idx]
            let bounds = obj.bounds
            let (hitBounds, isEccentric) = Self.hitEnvelope(for: obj, baseBounds: bounds)
            entryBounds.append(bounds)
            entryHitBounds.append(hitBounds)
            entryCellRanges.append(.overflow)

            let outset = Self.renderOutset(for: obj)
            if outset > maxOutset { maxOutset = outset }

            if let tracked = obj as? any TrackedAnnotationObject {
                entryRevisions.append(tracked.mutationRevision)
                entryTags.append(tracked.spatialTag)
                indexByTag[tracked.spatialTag] = idx
                if isEccentric {
                    eccentricEllipseIndices.append(idx)
                }
                if !hitBounds.isNull,
                   hitBounds.minX > -Self.maxReasonableGridSpan,
                   hitBounds.maxX < Self.maxReasonableGridSpan,
                   hitBounds.minY > -Self.maxReasonableGridSpan,
                   hitBounds.maxY < Self.maxReasonableGridSpan {
                    if hitBounds.minX < worldMinX { worldMinX = hitBounds.minX }
                    if hitBounds.minY < worldMinY { worldMinY = hitBounds.minY }
                    if hitBounds.maxX > worldMaxX { worldMaxX = hitBounds.maxX }
                    if hitBounds.maxY > worldMaxY { worldMaxY = hitBounds.maxY }
                }
            } else {
                entryRevisions.append(0)
                entryTags.append(0)
                customObjectIndices.append(idx)
            }
        }
        cachedMaxRenderOutset = maxOutset

        // 2. Choose grid dimensions and cell size.
        let pad: CGFloat = 32
        gridMinX = worldMinX - pad
        gridMinY = worldMinY - pad
        gridMaxX = worldMaxX + pad
        gridMaxY = worldMaxY + pad

        let spanX = max(gridMaxX - gridMinX, 1)
        let spanY = max(gridMaxY - gridMinY, 1)
        let maxSpan = max(spanX, spanY)
        let cellSize = max(Self.baseCellSize, ceil(maxSpan / CGFloat(Self.maxGridDimension)))
        invCellSize = 1.0 / cellSize
        cols = max(1, min(Self.maxGridDimension, Int(ceil(spanX * invCellSize))))
        rows = max(1, min(Self.maxGridDimension, Int(ceil(spanY * invCellSize))))
        gridMaxX = gridMinX + CGFloat(cols) * cellSize
        gridMaxY = gridMinY + CGFloat(rows) * cellSize

        let numCells = cols &* rows
        if cellOffsets.count != numCells + 1 {
            cellOffsets = [Int](repeating: 0, count: numCells + 1)
        } else {
            for i in 0..<(numCells + 1) {
                cellOffsets[i] = 0
            }
        }

        // 3. Pass 1: count entries per cell and classify overflow objects.
        for idx in 0..<count {
            guard entryTags[idx] != 0 else { continue } // Custom objects stay in customObjectIndices.
            let range = computeCellRange(for: entryHitBounds[idx])
            if range == .overflow {
                overflowIndices.append(idx)
                continue
            }
            entryCellRanges[idx] = range
            var r = range.r0
            while r <= range.r1 {
                let rowBase = r &* cols
                var c = range.c0
                while c <= range.c1 {
                    cellOffsets[rowBase &+ c &+ 1] &+= 1
                    c &+= 1
                }
                r &+= 1
            }
        }

        // 4. Prefix sum to compute CSR offsets.
        var running = 0
        for i in 0..<numCells {
            let next = running &+ cellOffsets[i &+ 1]
            cellOffsets[i &+ 1] = next
            running = next
        }

        // 5. Pass 2: scatter object indices into flat CSR array in ascending zIndex order.
        if cellEntries.count < running {
            cellEntries = [Int](repeating: 0, count: running)
        }
        var writeCursors = cellOffsets
        for idx in 0..<count {
            let range = entryCellRanges[idx]
            if range == .overflow { continue }
            var r = range.r0
            while r <= range.r1 {
                let rowBase = r &* cols
                var c = range.c0
                while c <= range.c1 {
                    let cellIdx = rowBase &+ c
                    let dst = writeCursors[cellIdx]
                    cellEntries[dst] = idx
                    writeCursors[cellIdx] = dst &+ 1
                    c &+= 1
                }
                r &+= 1
            }
        }
    }

    // MARK: - Helpers

    @inline(__always)
    private func computeCellRange(for hitBounds: CGRect) -> CellRange {
        guard !hitBounds.isNull,
              cols > 0, rows > 0,
              hitBounds.minX >= gridMinX, hitBounds.maxX <= gridMaxX,
              hitBounds.minY >= gridMinY, hitBounds.maxY <= gridMaxY else {
            return .overflow
        }
        let c0 = cellCoord(hitBounds.minX, origin: gridMinX, invCellSize: invCellSize, limit: cols)
        let c1 = cellCoord(hitBounds.maxX, origin: gridMinX, invCellSize: invCellSize, limit: cols)
        let r0 = cellCoord(hitBounds.minY, origin: gridMinY, invCellSize: invCellSize, limit: rows)
        let r1 = cellCoord(hitBounds.maxY, origin: gridMinY, invCellSize: invCellSize, limit: rows)
        let cellCount = (c1 &- c0 &+ 1) &* (r1 &- r0 &+ 1)
        if cellCount > Self.maxCellsPerObject {
            return .overflow
        }
        return CellRange(c0: c0, c1: c1, r0: r0, r1: r1)
    }

    @inline(__always)
    private func cellCoord(_ coord: CGFloat, origin: CGFloat, invCellSize: CGFloat, limit: Int) -> Int {
        let scaled = (coord - origin) * invCellSize
        if !(scaled > 0) { return 0 }
        let maxIdx = CGFloat(limit &- 1)
        if scaled >= maxIdx { return limit &- 1 }
        return Int(floor(scaled))
    }

    @inline(__always)
    private func nextVisitStamp(count: Int) -> UInt32 {
        if visitStamp.count != count {
            visitStamp = [UInt32](repeating: 0, count: count)
            currentStamp = 1
            return 1
        }
        currentStamp &+= 1
        if currentStamp == 0 {
            for i in 0..<count {
                visitStamp[i] = 0
            }
            currentStamp = 1
        }
        return currentStamp
    }

    @inline(__always)
    private static func pointNearHitEnvelope(_ point: CGPoint, envelope: CGRect, pad: CGFloat) -> Bool {
        if envelope.isNull { return true }
        return point.x >= envelope.minX - pad
            && point.x <= envelope.maxX + pad
            && point.y >= envelope.minY - pad
            && point.y <= envelope.maxY + pad
    }

    private func checkSortedDescending(
        _ list: [Int],
        point: CGPoint,
        threshold: CGFloat,
        objects: [any AnnotationObject],
        bestIndex: inout Int
    ) {
        var pos = list.count &- 1
        while pos >= 0 {
            let idx = list[pos]
            if idx <= bestIndex {
                break
            }
            if objects[idx].hitTest(point: point, threshold: threshold) {
                bestIndex = idx
                break
            }
            pos &-= 1
        }
    }

    private func collectExtrasIntersecting(_ list: [Int], rect: CGRect, stamp: UInt32) {
        for idx in list {
            if visitStamp[idx] != stamp {
                visitStamp[idx] = stamp
                if entryBounds[idx].intersects(rect) {
                    matchedIndicesScratch.append(idx)
                }
            }
        }
    }

    private func collectCustomIntersecting(
        _ list: [Int],
        rect: CGRect,
        objects: [any AnnotationObject],
        stamp: UInt32
    ) {
        for idx in list {
            if visitStamp[idx] != stamp {
                visitStamp[idx] = stamp
                if objects[idx].bounds.intersects(rect) {
                    matchedIndicesScratch.append(idx)
                }
            }
        }
    }

    private func insertSortedUnique(_ value: Int, into array: inout [Int]) {
        // Common case: appending or matching last element.
        if let last = array.last {
            if last == value { return }
            if value > last {
                array.append(value)
                return
            }
        } else {
            array.append(value)
            return
        }
        var lo = 0
        var hi = array.count
        while lo < hi {
            let mid = (lo &+ hi) >> 1
            if array[mid] < value {
                lo = mid &+ 1
            } else {
                hi = mid
            }
        }
        if lo < array.count && array[lo] == value { return }
        array.insert(value, at: lo)
    }

    /// Computes the object's conservative hit-test envelope (without query `threshold`,
    /// except for eccentric ellipses pre-expanded up to `eccentricEllipseIndexedThreshold`).
    internal static func hitEnvelope(
        for object: any AnnotationObject,
        baseBounds: CGRect
    ) -> (envelope: CGRect, isEccentricEllipse: Bool) {
        let std = baseBounds.standardized
        guard !std.isNull, !std.isInfinite,
              std.origin.x.isFinite, std.origin.y.isFinite,
              std.size.width.isFinite, std.size.height.isFinite else {
            return (.null, false)
        }
        let halfLW = max(0, object.style.lineWidth * 0.5)
        if object is EllipseObject {
            let rx = std.width * 0.5
            let ry = std.height * 0.5
            if rx > 0 && ry > 0 {
                let rMin = min(rx, ry)
                let rMax = max(rx, ry)
                if rMax > 2 * rMin {
                    let maxFactor = sqrt(1.0 + (eccentricEllipseIndexedThreshold + halfLW) / rMin) - 1.0
                    let extraX = max(halfLW, rx * maxFactor)
                    let extraY = max(halfLW, ry * maxFactor)
                    let expanded = std.insetBy(dx: -extraX, dy: -extraY)
                    if expanded.origin.x.isFinite, expanded.origin.y.isFinite,
                       expanded.size.width.isFinite, expanded.size.height.isFinite {
                        return (expanded, true)
                    }
                    return (.null, true)
                }
            }
            return (std.insetBy(dx: -halfLW, dy: -halfLW), false)
        }
        return (std.insetBy(dx: -halfLW, dy: -halfLW), false)
    }

    @inline(__always)
    internal static func renderOutset(for object: any AnnotationObject) -> CGFloat {
        if object is SpotlightObject {
            return 4
        }
        if let arrow = object as? ArrowObject {
            return max(arrow.headLength, arrow.style.lineWidth * 3) * 0.4 + arrow.style.lineWidth + 4
        }
        if object is PixelateObject {
            return 2
        }
        if object is TextObject {
            return max(object.style.lineWidth, 8) + 4
        }
        return max(object.style.lineWidth, 4) + 4
    }
}
