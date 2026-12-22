import CoreGraphics
import SharedKit

public typealias CaptureSelectionResizeHandle = SelectionResizeHandle

public enum CaptureSelectionHitTarget: Sendable, Equatable {
    case move
    case resize(CaptureSelectionResizeHandle)
}

public enum CaptureSelectionGeometry {
    /// The aspect ratio to apply while creating or resizing a selection.
    /// Holding Shift locks the selection to a 1:1 square, overriding any active
    /// preset ratio; otherwise the preset ratio (if any) is used.
    public static func selectionAspectRatio(presetRatio: CGFloat?, squareLock: Bool) -> CGFloat? {
        squareLock ? 1 : presetRatio
    }

    public static func rect(
        from startPoint: CGPoint,
        to currentPoint: CGPoint,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let start = SelectionRectGeometry.clamp(startPoint, to: bounds)
        let current = SelectionRectGeometry.clamp(currentPoint, to: bounds)
        let minWidth = min(max(1, minSize.width), bounds.width)
        let minHeight = min(max(1, minSize.height), bounds.height)

        var minX = min(start.x, current.x)
        var maxX = max(start.x, current.x)
        var minY = min(start.y, current.y)
        var maxY = max(start.y, current.y)

        if maxX - minX < minWidth {
            if current.x >= start.x {
                maxX = min(bounds.maxX, start.x + minWidth)
                minX = max(bounds.minX, maxX - minWidth)
            } else {
                minX = max(bounds.minX, start.x - minWidth)
                maxX = min(bounds.maxX, minX + minWidth)
            }
        }

        if maxY - minY < minHeight {
            if current.y >= start.y {
                maxY = min(bounds.maxY, start.y + minHeight)
                minY = max(bounds.minY, maxY - minHeight)
            } else {
                minY = max(bounds.minY, start.y - minHeight)
                maxY = min(bounds.maxY, minY + minHeight)
            }
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Creates an aspect-ratio-locked selection from `startPoint` to `currentPoint`.
    ///
    /// When `centered` is `false` (the default), `startPoint` stays a corner.
    /// When `centered` is `true`, `startPoint` is the midpoint and the pointer
    /// distance is the half-extent.
    public static func rect(
        from startPoint: CGPoint,
        to currentPoint: CGPoint,
        in bounds: CGRect,
        minSize: CGSize,
        aspectRatio: CGFloat,
        centered: Bool = false
    ) -> CGRect {
        guard aspectRatio > 0 else {
            return rect(
                from: startPoint,
                to: currentPoint,
                in: bounds,
                minSize: minSize
            )
        }

        let start = SelectionRectGeometry.clamp(startPoint, to: bounds)
        let current = SelectionRectGeometry.clamp(currentPoint, to: bounds)
        let targetWidth = abs(current.x - start.x)
        let targetHeight = abs(current.y - start.y)

        if centered {
            return SelectionRectGeometry.centeredAspectRatioRect(
                centeredAt: start,
                targetWidth: targetWidth,
                targetHeight: targetHeight,
                aspectRatio: aspectRatio,
                in: bounds,
                minSize: minSize
            )
        }

        let horizontalDirection = direction(
            from: start.x,
            to: current.x,
            minimumBound: bounds.minX,
            maximumBound: bounds.maxX
        )
        let verticalDirection = direction(
            from: start.y,
            to: current.y,
            minimumBound: bounds.minY,
            maximumBound: bounds.maxY
        )

        return SelectionRectGeometry.aspectRatioRect(
            anchoredAt: start,
            horizontalDirection: horizontalDirection,
            verticalDirection: verticalDirection,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            aspectRatio: aspectRatio,
            in: bounds,
            minSize: minSize
        )
    }

    public static func move(
        _ selectionRect: CGRect,
        by delta: CGVector,
        in bounds: CGRect
    ) -> CGRect {
        SelectionRectGeometry.move(selectionRect, by: delta, in: bounds)
    }

    /// Moves a selection by a keyboard step, stopping at the edges of `bounds`
    /// without changing its size.
    public static func nudge(_ rect: CGRect, delta: CGPoint, in bounds: CGRect) -> CGRect {
        move(rect, by: CGVector(dx: delta.x, dy: delta.y), in: bounds)
    }

    public static func fixedSize(
        _ size: CGSize,
        centeredAt center: CGPoint,
        in bounds: CGRect
    ) -> CGRect {
        let width = min(max(1, size.width), bounds.width)
        let height = min(max(1, size.height), bounds.height)
        let rect = CGRect(
            x: center.x - width / 2,
            y: center.y - height / 2,
            width: width,
            height: height
        )

        return move(rect, by: .zero, in: bounds)
    }

    public static func fit(
        _ selectionRect: CGRect,
        aspectRatio: CGFloat,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let rect = selectionRect.standardized
        guard aspectRatio > 0,
              rect.width > 0,
              rect.height > 0 else {
            return move(rect, by: .zero, in: bounds)
        }

        let minWidth = min(max(1, minSize.width), bounds.width)
        let minHeight = min(max(1, minSize.height), bounds.height)
        var width = rect.width
        var height = rect.height

        if width / height > aspectRatio {
            height = width / aspectRatio
        } else {
            width = height * aspectRatio
        }

        if width < minWidth {
            width = minWidth
            height = width / aspectRatio
        }
        if height < minHeight {
            height = minHeight
            width = height * aspectRatio
        }

        let maxWidth = bounds.width
        let maxHeight = bounds.height
        if width > maxWidth {
            width = maxWidth
            height = width / aspectRatio
        }
        if height > maxHeight {
            height = maxHeight
            width = height * aspectRatio
        }

        return fixedSize(
            CGSize(width: width, height: height),
            centeredAt: CGPoint(x: rect.midX, y: rect.midY),
            in: bounds
        )
    }

    public static func resize(
        _ selectionRect: CGRect,
        handle: CaptureSelectionResizeHandle,
        to point: CGPoint,
        in bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        SelectionRectGeometry.resize(
            selectionRect,
            handle: handle,
            to: point,
            in: bounds,
            minSize: minSize
        )
    }

    public static func resize(
        _ selectionRect: CGRect,
        handle: CaptureSelectionResizeHandle,
        to point: CGPoint,
        in bounds: CGRect,
        minSize: CGSize,
        aspectRatio: CGFloat
    ) -> CGRect {
        SelectionRectGeometry.resize(
            selectionRect,
            handle: handle,
            to: point,
            in: bounds,
            minSize: minSize,
            aspectRatio: aspectRatio
        )
    }

    public static func hitTarget(
        at point: CGPoint,
        selectionRect: CGRect,
        hitSlop: CGFloat
    ) -> CaptureSelectionHitTarget? {
        let slop = max(1, hitSlop)
        return hitTarget(
            at: point,
            selectionRect: selectionRect,
            innerSlop: slop,
            outerSlop: slop
        )
    }

    /// Asymmetric hit test: `innerSlop` bounds how far the resize hot zone
    /// reaches *inside* the selection, `outerSlop` how far it reaches outside
    /// the border. Keeping the inner slop thin lets drags that start near—but
    /// inside—the edge begin an annotation instead of a resize, while points
    /// exactly on the border (or outside it) still resize.
    public static func hitTarget(
        at point: CGPoint,
        selectionRect: CGRect,
        innerSlop: CGFloat,
        outerSlop: CGFloat
    ) -> CaptureSelectionHitTarget? {
        let rect = selectionRect.standardized
        let inner = max(0, innerSlop)
        let outer = max(0, outerSlop)
        let center = CGPoint(x: rect.midX, y: rect.midY)

        if isNearCorner(point, corner: CGPoint(x: rect.minX, y: rect.maxY), toward: center, innerSlop: inner, outerSlop: outer) {
            return .resize(.topLeft)
        }
        if isNearCorner(point, corner: CGPoint(x: rect.maxX, y: rect.maxY), toward: center, innerSlop: inner, outerSlop: outer) {
            return .resize(.topRight)
        }
        if isNearCorner(point, corner: CGPoint(x: rect.maxX, y: rect.minY), toward: center, innerSlop: inner, outerSlop: outer) {
            return .resize(.bottomRight)
        }
        if isNearCorner(point, corner: CGPoint(x: rect.minX, y: rect.minY), toward: center, innerSlop: inner, outerSlop: outer) {
            return .resize(.bottomLeft)
        }
        if point.x >= rect.minX, point.x <= rect.maxX {
            if isNearEdge(inwardDistance: rect.maxY - point.y, innerSlop: inner, outerSlop: outer) {
                return .resize(.top)
            }
            if isNearEdge(inwardDistance: point.y - rect.minY, innerSlop: inner, outerSlop: outer) {
                return .resize(.bottom)
            }
        }
        if point.y >= rect.minY, point.y <= rect.maxY {
            if isNearEdge(inwardDistance: rect.maxX - point.x, innerSlop: inner, outerSlop: outer) {
                return .resize(.right)
            }
            if isNearEdge(inwardDistance: point.x - rect.minX, innerSlop: inner, outerSlop: outer) {
                return .resize(.left)
            }
        }
        if rect.contains(point) {
            return .move
        }

        return nil
    }

    private static func isNearCorner(
        _ point: CGPoint,
        corner: CGPoint,
        toward center: CGPoint,
        innerSlop: CGFloat,
        outerSlop: CGFloat
    ) -> Bool {
        let xIsInside = center.x >= corner.x ? point.x >= corner.x : point.x <= corner.x
        let yIsInside = center.y >= corner.y ? point.y >= corner.y : point.y <= corner.y
        let xSlop = xIsInside ? innerSlop : outerSlop
        let ySlop = yIsInside ? innerSlop : outerSlop
        return abs(point.x - corner.x) <= xSlop && abs(point.y - corner.y) <= ySlop
    }

    /// `inwardDistance` is the point's signed distance from the edge, positive
    /// toward the inside of the selection.
    private static func isNearEdge(
        inwardDistance: CGFloat,
        innerSlop: CGFloat,
        outerSlop: CGFloat
    ) -> Bool {
        inwardDistance >= 0
            ? inwardDistance <= innerSlop
            : -inwardDistance <= outerSlop
    }

    private static func direction(
        from start: CGFloat,
        to current: CGFloat,
        minimumBound: CGFloat,
        maximumBound: CGFloat
    ) -> CGFloat {
        if current > start {
            return 1
        }
        if current < start {
            return -1
        }
        if maximumBound - start >= start - minimumBound {
            return 1
        }
        return -1
    }
}
