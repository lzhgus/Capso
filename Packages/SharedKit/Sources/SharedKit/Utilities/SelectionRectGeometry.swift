// Packages/SharedKit/Sources/SharedKit/Utilities/SelectionRectGeometry.swift

import CoreGraphics

/// Corner and edge handles for resizing a rectangular selection.
public enum SelectionResizeHandle: Sendable, Equatable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
}

/// Shared pure geometry calculations for moving, resizing, and aspect-ratio-clamping
/// rectangular selections across capture and recording flows.
public enum SelectionRectGeometry {
    public static func move(
        _ selectionRect: CGRect,
        by delta: CGVector,
        in bounds: CGRect
    ) -> CGRect {
        let rect = selectionRect.standardized
        let width = min(rect.width, bounds.width)
        let height = min(rect.height, bounds.height)
        let x = clamp(rect.minX + delta.dx, min: bounds.minX, max: bounds.maxX - width)
        let y = clamp(rect.minY + delta.dy, min: bounds.minY, max: bounds.maxY - height)

        return CGRect(x: x, y: y, width: width, height: height)
    }

    public static func resize(
        _ selectionRect: CGRect,
        handle: SelectionResizeHandle,
        to point: CGPoint,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let standardized = selectionRect.standardized
        let point = clamp(point, to: bounds)
        let minWidth = min(max(1, minSize.width), bounds.width)
        let minHeight = min(max(1, minSize.height), bounds.height)

        // Ensure the starting rect fits within `bounds` with at least `minSize` so
        // dragging any handle can never invert `minX > maxX` or `minY > maxY`.
        var minX = clamp(standardized.minX, min: bounds.minX, max: bounds.maxX - minWidth)
        var maxX = clamp(standardized.maxX, min: minX + minWidth, max: bounds.maxX)
        var minY = clamp(standardized.minY, min: bounds.minY, max: bounds.maxY - minHeight)
        var maxY = clamp(standardized.maxY, min: minY + minHeight, max: bounds.maxY)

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

    public static func resize(
        _ selectionRect: CGRect,
        handle: SelectionResizeHandle,
        to point: CGPoint,
        in bounds: CGRect,
        minSize: CGSize,
        aspectRatio: CGFloat
    ) -> CGRect {
        guard aspectRatio > 0 else {
            return resize(
                selectionRect,
                handle: handle,
                to: point,
                in: bounds,
                minSize: minSize
            )
        }

        let rect = selectionRect.standardized
        let point = clamp(point, to: bounds)

        switch handle {
        case .top:
            return verticalEdgeAspectRatioRect(
                rect,
                movingTop: true,
                targetY: point.y,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        case .bottom:
            return verticalEdgeAspectRatioRect(
                rect,
                movingTop: false,
                targetY: point.y,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        case .right:
            return horizontalEdgeAspectRatioRect(
                rect,
                movingRight: true,
                targetX: point.x,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        case .left:
            return horizontalEdgeAspectRatioRect(
                rect,
                movingRight: false,
                targetX: point.x,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        case .topRight:
            return aspectRatioRect(
                anchoredAt: CGPoint(x: rect.minX, y: rect.minY),
                horizontalDirection: 1,
                verticalDirection: 1,
                targetWidth: point.x - rect.minX,
                targetHeight: point.y - rect.minY,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        case .topLeft:
            return aspectRatioRect(
                anchoredAt: CGPoint(x: rect.maxX, y: rect.minY),
                horizontalDirection: -1,
                verticalDirection: 1,
                targetWidth: rect.maxX - point.x,
                targetHeight: point.y - rect.minY,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        case .bottomRight:
            return aspectRatioRect(
                anchoredAt: CGPoint(x: rect.minX, y: rect.maxY),
                horizontalDirection: 1,
                verticalDirection: -1,
                targetWidth: point.x - rect.minX,
                targetHeight: rect.maxY - point.y,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        case .bottomLeft:
            return aspectRatioRect(
                anchoredAt: CGPoint(x: rect.maxX, y: rect.maxY),
                horizontalDirection: -1,
                verticalDirection: -1,
                targetWidth: rect.maxX - point.x,
                targetHeight: rect.maxY - point.y,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        }
    }

    /// Grows an aspect-ratio box from `center` so the pointer distance is the
    /// half-extent. Clamps the half-extent so the box stays inside `bounds`
    /// without sliding the center. A zero-length drag stays empty at `center`
    /// rather than jumping to `minSize`.
    public static func centeredAspectRatioRect(
        centeredAt center: CGPoint,
        targetWidth: CGFloat,
        targetHeight: CGFloat,
        aspectRatio: CGFloat,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let desiredHalfHeight = max(targetHeight, targetWidth / aspectRatio)
        guard desiredHalfHeight > 0 else {
            return CGRect(x: center.x, y: center.y, width: 0, height: 0)
        }

        let maximumHalfWidth = min(center.x - bounds.minX, bounds.maxX - center.x)
        let maximumHalfHeight = min(center.y - bounds.minY, bounds.maxY - center.y)
        let maximumRatioHalfHeight = min(maximumHalfHeight, maximumHalfWidth / aspectRatio)
        let minimum = aspectRatioMinimumSize(aspectRatio: aspectRatio, minSize: minSize)
        let halfHeight = constrainedDimension(
            desiredHalfHeight,
            minimum: minimum.height / 2,
            maximum: maximumRatioHalfHeight
        )
        let halfWidth = halfHeight * aspectRatio

        return CGRect(
            x: center.x - halfWidth,
            y: center.y - halfHeight,
            width: halfWidth * 2,
            height: halfHeight * 2
        )
    }

    public static func aspectRatioRect(
        anchoredAt anchor: CGPoint,
        horizontalDirection: CGFloat,
        verticalDirection: CGFloat,
        targetWidth: CGFloat,
        targetHeight: CGFloat,
        aspectRatio: CGFloat,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let maximumWidth = horizontalDirection >= 0
            ? bounds.maxX - anchor.x
            : anchor.x - bounds.minX
        let maximumHeight = verticalDirection >= 0
            ? bounds.maxY - anchor.y
            : anchor.y - bounds.minY
        let maximumRatioHeight = min(maximumHeight, maximumWidth / aspectRatio)
        let minimum = aspectRatioMinimumSize(aspectRatio: aspectRatio, minSize: minSize)
        let desiredHeight = max(0, targetHeight, targetWidth / aspectRatio)
        let height = constrainedDimension(
            desiredHeight,
            minimum: minimum.height,
            maximum: maximumRatioHeight
        )
        let width = height * aspectRatio
        let minX = horizontalDirection >= 0 ? anchor.x : anchor.x - width
        let minY = verticalDirection >= 0 ? anchor.y : anchor.y - height

        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    public static func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: clamp(point.x, min: bounds.minX, max: bounds.maxX),
            y: clamp(point.y, min: bounds.minY, max: bounds.maxY)
        )
    }

    public static func clamp(_ value: CGFloat, min minimum: CGFloat, max maximum: CGFloat) -> CGFloat {
        guard minimum <= maximum else { return minimum }
        return Swift.min(Swift.max(value, minimum), maximum)
    }

    // MARK: - Private Helpers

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
        let maximumVerticalHeight = movingTop
            ? bounds.maxY - anchoredY
            : anchoredY - bounds.minY
        let maximumCenteredWidth = 2 * min(centerX - bounds.minX, bounds.maxX - centerX)
        let maximumHeight = min(maximumVerticalHeight, maximumCenteredWidth / aspectRatio)
        let desiredHeight = max(0, movingTop ? targetY - anchoredY : anchoredY - targetY)
        let minimum = aspectRatioMinimumSize(aspectRatio: aspectRatio, minSize: minSize)
        let height = constrainedDimension(
            desiredHeight,
            minimum: minimum.height,
            maximum: maximumHeight
        )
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
        let maximumHorizontalWidth = movingRight
            ? bounds.maxX - anchoredX
            : anchoredX - bounds.minX
        let maximumCenteredHeight = 2 * min(centerY - bounds.minY, bounds.maxY - centerY)
        let maximumWidth = min(maximumHorizontalWidth, maximumCenteredHeight * aspectRatio)
        let desiredWidth = max(0, movingRight ? targetX - anchoredX : anchoredX - targetX)
        let minimum = aspectRatioMinimumSize(aspectRatio: aspectRatio, minSize: minSize)
        let width = constrainedDimension(
            desiredWidth,
            minimum: minimum.width,
            maximum: maximumWidth
        )
        let height = width / aspectRatio
        let x = movingRight ? anchoredX : anchoredX - width
        let y = centerY - height / 2

        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func aspectRatioMinimumSize(
        aspectRatio: CGFloat,
        minSize: CGSize
    ) -> CGSize {
        let minWidth = max(1, minSize.width)
        let minHeight = max(1, minSize.height)
        let width = max(minWidth, minHeight * aspectRatio)
        let height = max(minHeight, width / aspectRatio)

        return CGSize(width: height * aspectRatio, height: height)
    }

    private static func constrainedDimension(
        _ value: CGFloat,
        minimum: CGFloat,
        maximum: CGFloat
    ) -> CGFloat {
        let maximum = max(0, maximum)
        guard maximum > 0 else { return 0 }

        let minimum = min(max(1, minimum), maximum)
        return clamp(value, min: minimum, max: maximum)
    }
}
