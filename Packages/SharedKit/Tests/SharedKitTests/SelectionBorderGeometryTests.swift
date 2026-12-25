// Packages/SharedKit/Tests/SharedKitTests/SelectionBorderGeometryTests.swift

import CoreGraphics
import Testing
import SharedKit

@Suite("SelectionBorderGeometry")
struct SelectionBorderGeometryTests {
    @Test("Hit-tests corners, edge midpoints, border rim, and leaves interior/outside click-through")
    func hitTargetRegions() {
        let rect = CGRect(x: 100, y: 100, width: 400, height: 300)

        // 4 corners
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 400), selectionRect: rect) == .resize(.topLeft))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 400), selectionRect: rect) == .resize(.topRight))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 100), selectionRect: rect) == .resize(.bottomRight))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 100), selectionRect: rect) == .resize(.bottomLeft))

        // 4 edge midpoints
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 400), selectionRect: rect) == .resize(.top))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 100), selectionRect: rect) == .resize(.bottom))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 250), selectionRect: rect) == .resize(.left))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 250), selectionRect: rect) == .resize(.right))

        // Border rim between corner and midpoint triggers move
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 200, y: 400), selectionRect: rect) == .move)
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 180), selectionRect: rect) == .move)

        // Interior and far outside stay click-through (nil)
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 250), selectionRect: rect) == nil)
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 20, y: 20), selectionRect: rect) == nil)
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 10, y: 10), selectionRect: .zero) == nil)
    }

    @Test("Drag resize and move clamp to bounds and minimum size")
    func dragResizeAndMoveClamping() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let initial = CGRect(x: 100, y: 100, width: 400, height: 300)

        let resized = SelectionBorderGeometry.applyDrag(
            target: .resize(.topRight),
            initialRect: initial,
            startPoint: CGPoint(x: 500, y: 400),
            currentPoint: CGPoint(x: 620, y: 480),
            bounds: bounds
        )
        #expect(resized == CGRect(x: 100, y: 100, width: 520, height: 380))

        let clampedMin = SelectionBorderGeometry.applyDrag(
            target: .resize(.right),
            initialRect: initial,
            startPoint: CGPoint(x: 500, y: 250),
            currentPoint: CGPoint(x: 105, y: 250),
            bounds: bounds
        )
        #expect(clampedMin.width == SelectionBorderGeometry.minSelectionSize.width)

        let moved = SelectionBorderGeometry.applyDrag(
            target: .move,
            initialRect: initial,
            startPoint: CGPoint(x: 200, y: 400),
            currentPoint: CGPoint(x: 1600, y: 1200),
            bounds: bounds
        )
        #expect(moved.maxX == bounds.maxX)
        #expect(moved.maxY == bounds.maxY)
        #expect(moved.size == initial.size)
    }

    @Test("Aspect-ratio locked resize preserves initial aspect ratio across corner and edge drags")
    func aspectRatioLockedResize() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let initial = CGRect(x: 200, y: 200, width: 400, height: 200) // 2:1 ratio

        let corner = SelectionBorderGeometry.applyDrag(
            target: .resize(.topRight),
            initialRect: initial,
            startPoint: CGPoint(x: 600, y: 400),
            currentPoint: CGPoint(x: 800, y: 420),
            bounds: bounds,
            lockAspectRatio: true
        )
        #expect(abs((corner.width / corner.height) - 2.0) < 1e-6)
        #expect(corner.minX == initial.minX)
        #expect(corner.minY == initial.minY)

        let topEdge = SelectionBorderGeometry.applyDrag(
            target: .resize(.top),
            initialRect: initial,
            startPoint: CGPoint(x: 400, y: 400),
            currentPoint: CGPoint(x: 400, y: 500),
            bounds: bounds,
            lockAspectRatio: true
        )
        #expect(abs((topEdge.width / topEdge.height) - 2.0) < 1e-6)
        #expect(abs(topEdge.midX - initial.midX) < 1e-6)
        #expect(topEdge.minY == initial.minY)
    }

    @Test("windowFrame expands selectionRect outward by padding on all sides")
    func windowFramePadding() {
        let rect = CGRect(x: 50, y: 60, width: 300, height: 200)
        let padded = SelectionBorderGeometry.windowFrame(for: rect)
        let p = SelectionBorderGeometry.padding
        #expect(padded == CGRect(x: 50 - p, y: 60 - p, width: 300 + 2 * p, height: 200 + 2 * p))
    }

    @Test("Zero inward hit slop leaves interior edges pass-through for subtitle band handles while keeping outer rim interactive")
    func zeroInwardHitSlopLeavesInteriorUnoccluded() {
        let rect = CGRect(x: 100, y: 100, width: 400, height: 300)

        // Default bottom subtitle-band grab pill sits 2..5pt inside bottom edge at midX.
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 102), selectionRect: rect, inwardHitSlop: 0) == nil)
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 105), selectionRect: rect, inwardHitSlop: 0) == nil)
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 102, y: 102), selectionRect: rect, inwardHitSlop: 0) == nil)

        // Exact border line and outward slop remain grabbable for resize and move.
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 100), selectionRect: rect, inwardHitSlop: 0) == .resize(.bottom))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 95), selectionRect: rect, inwardHitSlop: 0) == .resize(.bottom))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 100), selectionRect: rect, inwardHitSlop: 0) == .resize(.bottomLeft))
        #expect(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 200, y: 96), selectionRect: rect, inwardHitSlop: 0) == .move)
    }

    @Test("Resizing a selection that starts outside clamping bounds never produces an inverted negative-size rect")
    func resizeStartingOutsideBoundsNeverInverts() {
        let visibleBounds = CGRect(x: 0, y: 80, width: 1440, height: 800)
        let dockRect = CGRect(x: 100, y: 10, width: 200, height: 60)

        let resized = SelectionBorderGeometry.applyDrag(
            target: .resize(.bottom),
            initialRect: dockRect,
            startPoint: CGPoint(x: 200, y: 10),
            currentPoint: CGPoint(x: 200, y: 20),
            bounds: visibleBounds
        )
        #expect(resized.width >= SelectionBorderGeometry.minSelectionSize.width)
        #expect(resized.height >= SelectionBorderGeometry.minSelectionSize.height)
        #expect(resized.minY >= visibleBounds.minY)
        #expect(resized.maxY <= visibleBounds.maxY)
    }
}
