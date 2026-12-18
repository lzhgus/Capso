import CoreGraphics

/// Geometry helpers for scrolling capture selection and ScreenCaptureKit rects.
public enum ScrollCaptureGeometry {
    /// Clamps a screen-local, bottom-left selection into the screen-local
    /// `visibleFrame` so Dock / menu bar never enter the capture rect.
    public static func clampedScreenLocalSelection(
        selectionRect: CGRect,
        screenFrame: CGRect,
        visibleFrame: CGRect
    ) -> CGRect {
        let selection = selectionRect.standardized
        let screen = screenFrame.standardized
        let visible = visibleFrame.standardized

        guard selection.width > 0,
              selection.height > 0,
              screen.width > 0,
              screen.height > 0,
              visible.width > 0,
              visible.height > 0 else {
            return .null
        }

        let localVisible = CGRect(
            x: visible.minX - screen.minX,
            y: visible.minY - screen.minY,
            width: visible.width,
            height: visible.height
        )
        let intersection = selection.intersection(localVisible)
        return intersection.isNull || intersection.isEmpty ? .null : intersection
    }

    /// Converts a screen-local bottom-left rect into a top-left rect for
    /// ScreenCaptureKit's `sourceRect` (relative to the display origin).
    public static func topLeftCaptureRect(
        screenLocalSelection: CGRect,
        screenHeight: CGFloat
    ) -> CGRect {
        CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: screenLocalSelection.standardized,
            screenHeight: screenHeight
        )
    }

    /// Computes the border window frame (in global screen coordinates) and
    /// view-local stroke path rect so that a centered stroke of `lineWidth`
    /// renders strictly outside `selectionRect` with no inward overlap and no
    /// outer clipping against the border window bounds.
    public static func borderLayout(
        selectionRect: CGRect,
        lineWidth: CGFloat,
        outerMargin: CGFloat = 0.5
    ) -> (windowFrame: CGRect, strokeRect: CGRect) {
        let selection = selectionRect.standardized
        let stroke = max(0, lineWidth)
        let margin = max(0, outerMargin)
        let padding = stroke + margin
        let windowFrame = selection.insetBy(dx: -padding, dy: -padding)
        let strokeRect = borderStrokeRect(
            in: CGRect(origin: .zero, size: windowFrame.size),
            lineWidth: stroke,
            outerMargin: margin
        )
        return (windowFrame, strokeRect)
    }

    /// Computes the view-local stroke path rect inside a border view whose
    /// `bounds` extend `lineWidth + outerMargin` beyond the selection on each side.
    public static func borderStrokeRect(
        in bounds: CGRect,
        lineWidth: CGFloat,
        outerMargin: CGFloat = 0.5
    ) -> CGRect {
        let inset = max(0, lineWidth) / 2 + max(0, outerMargin)
        return bounds.standardized.insetBy(dx: inset, dy: inset)
    }
}
