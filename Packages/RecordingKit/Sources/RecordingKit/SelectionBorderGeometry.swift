// Packages/RecordingKit/Sources/RecordingKit/SelectionBorderGeometry.swift

import CoreGraphics

/// Corner and edge handles for resizing a pre-recording selection border.
public enum SelectionBorderResizeHandle: Equatable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
}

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
            return move(initialRect, by: delta, in: bounds)
        case .resize(let handle):
            if lockAspectRatio, initialRect.height > 0 {
                let ratio = initialRect.width / initialRect.height
                return resize(
                    initialRect,
                    handle: handle,
                    to: currentPoint,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio
                )
            }
            return resize(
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

    // MARK: - Private Geometry Helpers

    private static func move(_ selectionRect: CGRect, by delta: CGVector, in bounds: CGRect) -> CGRect {
        let rect = selectionRect.standardized
        let width = min(rect.width, bounds.width)
        let height = min(rect.height, bounds.height)
        let x = clamp(rect.minX + delta.dx, min: bounds.minX, max: bounds.maxX - width)
        let y = clamp(rect.minY + delta.dy, min: bounds.minY, max: bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func resize(
        _ selectionRect: CGRect,
        handle: SelectionBorderResizeHandle,
        to point: CGPoint,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let rect = selectionRect.standardized
        let point = clamp(point, to: bounds)
        let minWidth = min(max(1, minSize.width), bounds.width)
        let minHeight = min(max(1, minSize.height), bounds.height)

        var minX = rect.minX
        var maxX = rect.maxX
        var minY = rect.minY
        var maxY = rect.maxY

        switch handle {
        case .topLeft:
            minX = clamp(point.x, min: bounds.minX, max: maxX - minWidth)
            maxY = clamp(point.y, min: minY + minHeight, max: bounds.maxY)
        case .top:
            maxY = clamp(point.y, min: minY + minHeight, max: bounds.maxY)
        case .topRight:
            maxX = clamp(point.x, min: minX + minWidth, max: bounds.maxX)
            maxY = clamp(point.y, min: minY + minHeight, max: bounds.maxY)
        case .right:
            maxX = clamp(point.x, min: minX + minWidth, max: bounds.maxX)
        case .bottomRight:
            maxX = clamp(point.x, min: minX + minWidth, max: bounds.maxX)
            minY = clamp(point.y, min: bounds.minY, max: maxY - minHeight)
        case .bottom:
            minY = clamp(point.y, min: bounds.minY, max: maxY - minHeight)
        case .bottomLeft:
            minX = clamp(point.x, min: bounds.minX, max: maxX - minWidth)
            minY = clamp(point.y, min: bounds.minY, max: maxY - minHeight)
        case .left:
            minX = clamp(point.x, min: bounds.minX, max: maxX - minWidth)
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func resize(
        _ selectionRect: CGRect,
        handle: SelectionBorderResizeHandle,
        to point: CGPoint,
        in bounds: CGRect,
        minSize: CGSize,
        aspectRatio: CGFloat
    ) -> CGRect {
        guard aspectRatio > 0 else {
            return resize(selectionRect, handle: handle, to: point, in: bounds, minSize: minSize)
        }

        let rect = selectionRect.standardized
        let point = clamp(point, to: bounds)

        switch handle {
        case .top:
            return verticalEdgeAspectRatioRect(
                rect, movingTop: true, targetY: point.y,
                aspectRatio: aspectRatio, in: bounds, minSize: minSize
            )
        case .bottom:
            return verticalEdgeAspectRatioRect(
                rect, movingTop: false, targetY: point.y,
                aspectRatio: aspectRatio, in: bounds, minSize: minSize
            )
        case .right:
            return horizontalEdgeAspectRatioRect(
                rect, movingRight: true, targetX: point.x,
                aspectRatio: aspectRatio, in: bounds, minSize: minSize
            )
        case .left:
            return horizontalEdgeAspectRatioRect(
                rect, movingRight: false, targetX: point.x,
                aspectRatio: aspectRatio, in: bounds, minSize: minSize
            )
        case .topRight:
            return aspectRatioRect(
                anchoredAt: CGPoint(x: rect.minX, y: rect.minY),
                horizontalDirection: 1, verticalDirection: 1,
                targetWidth: point.x - rect.minX, targetHeight: point.y - rect.minY,
                aspectRatio: aspectRatio, in: bounds, minSize: minSize
            )
        case .topLeft:
            return aspectRatioRect(
                anchoredAt: CGPoint(x: rect.maxX, y: rect.minY),
                horizontalDirection: -1, verticalDirection: 1,
                targetWidth: rect.maxX - point.x, targetHeight: point.y - rect.minY,
                aspectRatio: aspectRatio, in: bounds, minSize: minSize
            )
        case .bottomRight:
            return aspectRatioRect(
                anchoredAt: CGPoint(x: rect.minX, y: rect.maxY),
                horizontalDirection: 1, verticalDirection: -1,
                targetWidth: point.x - rect.minX, targetHeight: rect.maxY - point.y,
                aspectRatio: aspectRatio, in: bounds, minSize: minSize
            )
        case .bottomLeft:
            return aspectRatioRect(
                anchoredAt: CGPoint(x: rect.maxX, y: rect.maxY),
                horizontalDirection: -1, verticalDirection: -1,
                targetWidth: rect.maxX - point.x, targetHeight: rect.maxY - point.y,
                aspectRatio: aspectRatio, in: bounds, minSize: minSize
            )
        }
    }

    private static func aspectRatioRect(
        anchoredAt anchor: CGPoint,
        horizontalDirection: CGFloat,
        verticalDirection: CGFloat,
        targetWidth: CGFloat,
        targetHeight: CGFloat,
        aspectRatio: CGFloat,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let maximumWidth = horizontalDirection >= 0 ? bounds.maxX - anchor.x : anchor.x - bounds.minX
        let maximumHeight = verticalDirection >= 0 ? bounds.maxY - anchor.y : anchor.y - bounds.minY
        let maximumRatioHeight = min(maximumHeight, maximumWidth / aspectRatio)
        let minimum = aspectRatioMinimumSize(aspectRatio: aspectRatio, minSize: minSize)
        let desiredHeight = max(0, targetHeight, targetWidth / aspectRatio)
        let height = constrainedDimension(desiredHeight, minimum: minimum.height, maximum: maximumRatioHeight)
        let width = height * aspectRatio
        let minX = horizontalDirection >= 0 ? anchor.x : anchor.x - width
        let minY = verticalDirection >= 0 ? anchor.y : anchor.y - height
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    private static func verticalEdgeAspectRatioRect(
        _ selectionRect: CGRect,
        movingTop: Bool,
        targetY: CGFloat,
        aspectRatio: CGFloat,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let rect = selectionRect.standardized
        let anchoredY = movingTop ? rect.minY : rect.maxY
        let centerX = rect.midX
        let maximumVerticalHeight = movingTop ? bounds.maxY - anchoredY : anchoredY - bounds.minY
        let maximumCenteredWidth = 2 * min(centerX - bounds.minX, bounds.maxX - centerX)
        let maximumHeight = min(maximumVerticalHeight, maximumCenteredWidth / aspectRatio)
        let desiredHeight = max(0, movingTop ? targetY - anchoredY : anchoredY - targetY)
        let minimum = aspectRatioMinimumSize(aspectRatio: aspectRatio, minSize: minSize)
        let height = constrainedDimension(desiredHeight, minimum: minimum.height, maximum: maximumHeight)
        let width = height * aspectRatio
        let x = centerX - width / 2
        let y = movingTop ? anchoredY : anchoredY - height
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func horizontalEdgeAspectRatioRect(
        _ selectionRect: CGRect,
        movingRight: Bool,
        targetX: CGFloat,
        aspectRatio: CGFloat,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let rect = selectionRect.standardized
        let anchoredX = movingRight ? rect.minX : rect.maxX
        let centerY = rect.midY
        let maximumHorizontalWidth = movingRight ? bounds.maxX - anchoredX : anchoredX - bounds.minX
        let maximumCenteredHeight = 2 * min(centerY - bounds.minY, bounds.maxY - centerY)
        let maximumWidth = min(maximumHorizontalWidth, maximumCenteredHeight * aspectRatio)
        let desiredWidth = max(0, movingRight ? targetX - anchoredX : anchoredX - targetX)
        let minimum = aspectRatioMinimumSize(aspectRatio: aspectRatio, minSize: minSize)
        let width = constrainedDimension(desiredWidth, minimum: minimum.width, maximum: maximumWidth)
        let height = width / aspectRatio
        let x = movingRight ? anchoredX : anchoredX - width
        let y = centerY - height / 2
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func aspectRatioMinimumSize(aspectRatio: CGFloat, minSize: CGSize) -> CGSize {
        let minWidth = max(1, minSize.width)
        let minHeight = max(1, minSize.height)
        let width = max(minWidth, minHeight * aspectRatio)
        let height = max(minHeight, width / aspectRatio)
        return CGSize(width: height * aspectRatio, height: height)
    }

    private static func constrainedDimension(_ value: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        let maximum = max(0, maximum)
        guard maximum > 0 else { return 0 }
        let minimum = min(max(1, minimum), maximum)
        return clamp(value, min: minimum, max: maximum)
    }

    private static func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: clamp(point.x, min: bounds.minX, max: bounds.maxX),
            y: clamp(point.y, min: bounds.minY, max: bounds.maxY)
        )
    }

    private static func clamp(_ value: CGFloat, min minimum: CGFloat, max maximum: CGFloat) -> CGFloat {
        guard minimum <= maximum else { return minimum }
        return Swift.min(Swift.max(value, minimum), maximum)
    }
}
