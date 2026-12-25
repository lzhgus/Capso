// Packages/SharedKit/Sources/SharedKit/Utilities/SelectionBorderGeometry.swift

import CoreGraphics

/// Interactive hit-test result for a hollow selection border.
/// Interior clicks return `nil` so underlying applications stay click-through.
public enum SelectionBorderHitTarget: Equatable, Sendable {
    case resize(SelectionResizeHandle)
    case move
}

/// Pure geometry calculations for an interactive hollow selection border shared
/// across live capture staging (scroll / subtitles) and pre-recording staging.
public enum SelectionBorderGeometry {
    public static let padding: CGFloat = 12
    public static let cornerHitRadius: CGFloat = 14
    public static let edgeHandleHalfLength: CGFloat = 16
    public static let rimHitSlop: CGFloat = 8
    public static let minSelectionSize = CGSize(width: 40, height: 40)

    /// Hit-tests a point in the same coordinate space as `selectionRect` (bottom-left origin).
    /// - Parameters:
    ///   - point: Candidate point in local border coordinates.
    ///   - selectionRect: The inner selection rectangle.
    ///   - inwardHitSlop: How many points inward from `selectionRect` edges the border
    ///     accepts pointer events. Pass `0` when an interior interactive overlay (such as
    ///     `SubtitleBandOverlay`) owns the interior right up to the selection edge.
    /// - Returns:
    ///   - `.resize(handle)` on the 4 corners and 4 edge midpoints
    ///   - `.move` on the remaining border rim
    ///   - `nil` inside the click-through interior or outside the rim
    public static func hitTarget(
        at point: CGPoint,
        selectionRect: CGRect,
        inwardHitSlop: CGFloat = rimHitSlop
    ) -> SelectionBorderHitTarget? {
        let rect = selectionRect.standardized
        guard rect.width > 0, rect.height > 0 else { return nil }
        let innerSlop = max(0, inwardHitSlop)
        let innerRect = rect.insetBy(dx: innerSlop, dy: innerSlop)
        if innerRect.width > 0, innerRect.height > 0,
           point.x > innerRect.minX, point.x < innerRect.maxX,
           point.y > innerRect.minY, point.y < innerRect.maxY {
            return nil
        }

        // 1. Corner handles take priority.
        let corners: [(CGPoint, SelectionResizeHandle)] = [
            (CGPoint(x: rect.minX, y: rect.maxY), .topLeft),
            (CGPoint(x: rect.maxX, y: rect.maxY), .topRight),
            (CGPoint(x: rect.maxX, y: rect.minY), .bottomRight),
            (CGPoint(x: rect.minX, y: rect.minY), .bottomLeft),
        ]
        for (corner, handle) in corners {
            if abs(point.x - corner.x) <= cornerHitRadius,
               abs(point.y - corner.y) <= cornerHitRadius {
                return .resize(handle)
            }
        }

        // 2. Edge midpoint handles.
        let halfEdgeX = min(edgeHandleHalfLength, max(6, rect.width * 0.2))
        let halfEdgeY = min(edgeHandleHalfLength, max(6, rect.height * 0.2))

        if point.y >= rect.maxY - innerSlop, point.y <= rect.maxY + rimHitSlop,
           abs(point.x - rect.midX) <= halfEdgeX {
            return .resize(.top)
        }
        if point.y >= rect.minY - rimHitSlop, point.y <= rect.minY + innerSlop,
           abs(point.x - rect.midX) <= halfEdgeX {
            return .resize(.bottom)
        }
        if point.x >= rect.minX - rimHitSlop, point.x <= rect.minX + innerSlop,
           abs(point.y - rect.midY) <= halfEdgeY {
            return .resize(.left)
        }
        if point.x >= rect.maxX - innerSlop, point.x <= rect.maxX + rimHitSlop,
           abs(point.y - rect.midY) <= halfEdgeY {
            return .resize(.right)
        }

        // 3. Remaining border rim drags to reposition the selection.
        let onTopRim = point.x >= rect.minX - rimHitSlop && point.x <= rect.maxX + rimHitSlop
            && point.y >= rect.maxY - innerSlop && point.y <= rect.maxY + rimHitSlop
        let onBottomRim = point.x >= rect.minX - rimHitSlop && point.x <= rect.maxX + rimHitSlop
            && point.y >= rect.minY - rimHitSlop && point.y <= rect.minY + innerSlop
        let onLeftRim = point.y >= rect.minY - rimHitSlop && point.y <= rect.maxY + rimHitSlop
            && point.x >= rect.minX - rimHitSlop && point.x <= rect.minX + innerSlop
        let onRightRim = point.y >= rect.minY - rimHitSlop && point.y <= rect.maxY + rimHitSlop
            && point.x >= rect.maxX - innerSlop && point.x <= rect.maxX + rimHitSlop

        if onTopRim || onBottomRim || onLeftRim || onRightRim {
            return .move
        }

        // Interior and far-outside points stay click-through.
        return nil
    }

    public static func applyDrag(
        target: SelectionBorderHitTarget,
        initialRect: CGRect,
        startPoint: CGPoint,
        currentPoint: CGPoint,
        bounds: CGRect,
        lockAspectRatio: Bool = false
    ) -> CGRect {
        switch target {
        case .move:
            let delta = CGVector(
                dx: currentPoint.x - startPoint.x,
                dy: currentPoint.y - startPoint.y
            )
            return SelectionRectGeometry.move(initialRect, by: delta, in: bounds)
        case .resize(let handle):
            if lockAspectRatio, initialRect.height > 0 {
                let ratio = initialRect.width / initialRect.height
                return SelectionRectGeometry.resize(
                    initialRect,
                    handle: handle,
                    to: currentPoint,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio
                )
            }
            return SelectionRectGeometry.resize(
                initialRect,
                handle: handle,
                to: currentPoint,
                in: bounds,
                minSize: minSelectionSize
            )
        }
    }

    public static func windowFrame(for selectionRect: CGRect) -> CGRect {
        selectionRect.insetBy(dx: -padding, dy: -padding)
    }
}
