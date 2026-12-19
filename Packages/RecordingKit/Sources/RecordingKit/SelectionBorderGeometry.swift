// Packages/RecordingKit/Sources/RecordingKit/SelectionBorderGeometry.swift

import CoreGraphics
import SharedKit

/// Corner and edge handles for resizing a pre-recording selection border.
public typealias SelectionBorderResizeHandle = SelectionResizeHandle

/// Interactive hit-test result for the pre-recording selection border.
/// Interior clicks return `nil` so underlying applications stay click-through.
public enum SelectionBorderHitTarget: Equatable, Sendable {
    case resize(SelectionBorderResizeHandle)
    case move
}

/// Pure geometry calculations for the interactive pre-recording selection border.
public enum SelectionBorderGeometry {
    public static let padding: CGFloat = 12
    public static let cornerHitRadius: CGFloat = 14
    public static let edgeHandleHalfLength: CGFloat = 16
    public static let rimHitSlop: CGFloat = 8
    public static let minSelectionSize = CGSize(width: 40, height: 40)

    /// Hit-tests a point in the same coordinate space as `selectionRect` (bottom-left origin).
    /// Returns:
    /// - `.resize(handle)` on the 4 corners and 4 edge midpoints
    /// - `.move` on the remaining 8pt border rim
    /// - `nil` inside the interior (click-through) or outside the rim
    public static func hitTarget(at point: CGPoint, selectionRect: CGRect) -> SelectionBorderHitTarget? {
        let rect = selectionRect.standardized
        guard rect.width > 0, rect.height > 0 else { return nil }

        // 1. Corner handles take priority.
        let corners: [(CGPoint, SelectionBorderResizeHandle)] = [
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

        if abs(point.y - rect.maxY) <= rimHitSlop,
           abs(point.x - rect.midX) <= halfEdgeX {
            return .resize(.top)
        }
        if abs(point.y - rect.minY) <= rimHitSlop,
           abs(point.x - rect.midX) <= halfEdgeX {
            return .resize(.bottom)
        }
        if abs(point.x - rect.minX) <= rimHitSlop,
           abs(point.y - rect.midY) <= halfEdgeY {
            return .resize(.left)
        }
        if abs(point.x - rect.maxX) <= rimHitSlop,
           abs(point.y - rect.midY) <= halfEdgeY {
            return .resize(.right)
        }

        // 3. Remaining border rim drags to reposition the selection.
        let onHorizontalRim = point.x >= rect.minX - rimHitSlop && point.x <= rect.maxX + rimHitSlop
            && (abs(point.y - rect.maxY) <= rimHitSlop || abs(point.y - rect.minY) <= rimHitSlop)
        let onVerticalRim = point.y >= rect.minY - rimHitSlop && point.y <= rect.maxY + rimHitSlop
            && (abs(point.x - rect.minX) <= rimHitSlop || abs(point.x - rect.maxX) <= rimHitSlop)

        if onHorizontalRim || onVerticalRim {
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
