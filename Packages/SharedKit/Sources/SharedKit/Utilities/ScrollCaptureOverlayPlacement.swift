import CoreGraphics

public enum OverlayHorizontalAlignment: Sendable, Equatable {
    case center
    case leading
}

/// Placement for the floating controls and preview of both screen-based long captures.
///
/// Coordinates are AppKit bottom-left. Bounds must be the screen's `visibleFrame`
/// so Dock and menu bar never cover the chrome.
public enum ScrollCaptureOverlayPlacement {
    public static let defaultControlsSize = CGSize(width: 300, height: 52)
    public static let defaultControlsGap: CGFloat = 10
    public static let defaultMargin: CGFloat = 8
    /// Margin shared with `CaptureAllInOneAnnotationOverlay` for the unified leading-anchored stage dock.
    public static let unifiedDockMargin: CGFloat = 12
    public static let defaultPreviewWidth: CGFloat = 180
    public static let defaultPreviewGap: CGFloat = 12
    public static let defaultMaxPreviewHeight: CGFloat = 400

    /// Prefer below the selection, then above, then inside the visible area.
    public static func controlsFrame(
        selectionRect: CGRect,
        visibleFrame: CGRect,
        controlsSize: CGSize = defaultControlsSize,
        preferTopInside: Bool = false,
        gap: CGFloat = defaultControlsGap,
        margin: CGFloat = defaultMargin,
        horizontalAlignment: OverlayHorizontalAlignment = .center
    ) -> CGRect {
        let selection = selectionRect.standardized
        let visible = visibleFrame.standardized
        let width = max(0, min(controlsSize.width, max(0, visible.width - margin * 2)))
        let height = max(0, min(controlsSize.height, max(0, visible.height - margin * 2)))

        let belowY = selection.minY - height - gap
        let aboveY = selection.maxY + gap

        let y: CGFloat
        if belowY >= visible.minY + margin {
            y = belowY
        } else if aboveY + height <= visible.maxY - margin {
            y = aboveY
        } else {
            y = OverlayPlacementMath.clampedOrigin(
                value: preferTopInside ? selection.maxY - height - margin : selection.minY + margin,
                lowerBound: visible.minY + margin,
                upperBound: visible.maxY - height - margin
            )
        }

        let preferredX: CGFloat = switch horizontalAlignment {
        case .center:
            selection.midX - width / 2
        case .leading:
            selection.minX
        }
        let x = OverlayPlacementMath.clampedOrigin(
            value: preferredX,
            lowerBound: visible.minX + margin,
            upperBound: visible.maxX - width - margin
        )

        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Use the left or right side. Only cover the selection when explicitly requested.
    public static func previewFrame(
        selectionRect: CGRect,
        visibleFrame: CGRect,
        avoiding controls: CGRect? = nil,
        allowInset: Bool = false,
        previewWidth: CGFloat = defaultPreviewWidth,
        maxPreviewHeight: CGFloat = defaultMaxPreviewHeight,
        minimumHeight: CGFloat = 0,
        gap: CGFloat = defaultPreviewGap,
        margin: CGFloat = defaultMargin
    ) -> CGRect? {
        let selection = selectionRect.standardized
        let visible = visibleFrame.standardized
        let width = max(0, min(previewWidth, max(0, visible.width - margin * 2)))
        guard width > 0 else { return nil }

        let leftX = selection.minX - width - gap
        let rightX = selection.maxX + gap
        let inset = leftX < visible.minX + margin && rightX + width > visible.maxX - margin
        guard !inset || allowInset else { return nil }
        let bounds = visible.insetBy(dx: margin, dy: margin)
        let x = inset ? bounds.minX : (leftX >= bounds.minX ? leftX : rightX)
        let preferredHeight = inset ? maxPreviewHeight : max(minimumHeight, selection.height)
        var height = min(preferredHeight, maxPreviewHeight, visible.height - 2 * margin)
        guard height > 0 else { return nil }
        var y = OverlayPlacementMath.clampedOrigin(
            value: inset ? bounds.maxY - height : selection.midY - height / 2,
            lowerBound: bounds.minY, upperBound: bounds.maxY - height
        )

        // A short selection can have a taller side preview and a wider toolbar.
        if let controls, controls.insetBy(dx: -gap, dy: -gap)
            .intersects(CGRect(x: x, y: y, width: width, height: height)) {
            let above = bounds.maxY - controls.maxY - gap
            let below = controls.minY - bounds.minY - gap
            let useAbove = min(above, below) >= height ? selection.midY >= controls.midY : above > below
            height = min(height, max(above, below))
            guard height > 0 else { return nil }
            y = useAbove ? controls.maxY + gap : controls.minY - gap - height
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
