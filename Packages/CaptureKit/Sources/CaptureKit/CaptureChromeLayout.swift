import CoreGraphics

public enum CaptureChromeDensity: Sendable {
    case mini
    case compact
    case regular
}

public enum CaptureToolbarEdge: Sendable, Equatable {
    case below
    case above
    case insideBottom
}

public struct CaptureUnifiedToolbarPlacement: Sendable, Equatable {
    public let edge: CaptureToolbarEdge
    public let panelFrame: CGRect
    /// True when the subbar sits below the main bar and its caret points up at the main bar.
    public let subbarPointsUp: Bool

    public init(edge: CaptureToolbarEdge, panelFrame: CGRect, subbarPointsUp: Bool) {
        self.edge = edge
        self.panelFrame = panelFrame
        self.subbarPointsUp = subbarPointsUp
    }
}

public struct CaptureSubbarHorizontalLayout: Sendable, Equatable {
    /// Horizontal offset from the container's center for positioning the subbar.
    public let subbarOffsetX: CGFloat
    /// Caret tip X coordinate in the subbar's local coordinate space (`0...subbarWidth`).
    public let caretXInSubbar: CGFloat

    public init(subbarOffsetX: CGFloat, caretXInSubbar: CGFloat) {
        self.subbarOffsetX = subbarOffsetX
        self.caretXInSubbar = caretXInSubbar
    }
}

public enum CaptureChromeLayout {
    public static func annotationDensity(for availableWidth: CGFloat) -> CaptureChromeDensity {
        if availableWidth < 480 {
            return .mini
        }
        if availableWidth < 1_000 {
            return .compact
        }
        return .regular
    }

    public static func annotationToolbarHeight(
        density: CaptureChromeDensity,
        showsOverflow: Bool
    ) -> CGFloat {
        switch density {
        case .mini, .compact:
            return showsOverflow ? 102 : 58
        case .regular:
            return 58
        }
    }

    public static func showsInlineTextEffects(for density: CaptureChromeDensity) -> Bool {
        density == .regular
    }

    /// Computes the AppKit screen frame and vertical orientation for the unified
    /// single-rail toolbar + optional anchored subbar panel.
    public static func unifiedToolbarPlacement(
        selectionRect: CGRect,
        visibleFrame: CGRect,
        contentSize: CGSize,
        shadowPadding: CGSize = CGSize(width: 14, height: 12),
        selectionGap: CGFloat = 10,
        margin: CGFloat = 12
    ) -> CaptureUnifiedToolbarPlacement {
        let maxPanelWidth = max(1, visibleFrame.width - margin * 2)
        let panelWidth = min(contentSize.width + shadowPadding.width * 2, maxPanelWidth)
        let panelHeight = min(
            contentSize.height + shadowPadding.height * 2,
            max(1, visibleFrame.height - margin * 2)
        )

        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - panelWidth - margin)
        let x = min(max(selectionRect.midX - panelWidth / 2, minX), maxX)

        // Visual chrome starts `shadowPadding.height` inside the panel, so offset
        // by shadowPadding.height to keep the visible gap equal to `selectionGap`.
        let belowY = selectionRect.minY - selectionGap - panelHeight + shadowPadding.height
        let aboveY = selectionRect.maxY + selectionGap - shadowPadding.height

        if belowY >= visibleFrame.minY + margin - shadowPadding.height {
            return CaptureUnifiedToolbarPlacement(
                edge: .below,
                panelFrame: CGRect(x: x, y: belowY, width: panelWidth, height: panelHeight),
                subbarPointsUp: true
            )
        }

        if aboveY + panelHeight <= visibleFrame.maxY - margin + shadowPadding.height {
            return CaptureUnifiedToolbarPlacement(
                edge: .above,
                panelFrame: CGRect(x: x, y: aboveY, width: panelWidth, height: panelHeight),
                subbarPointsUp: false
            )
        }

        let clampedY = max(
            visibleFrame.minY + margin,
            min(selectionRect.minY + margin, visibleFrame.maxY - panelHeight - margin)
        )
        return CaptureUnifiedToolbarPlacement(
            edge: .insideBottom,
            panelFrame: CGRect(x: x, y: clampedY, width: panelWidth, height: panelHeight),
            subbarPointsUp: false
        )
    }

    /// Aligns the caret subbar horizontally under the active tool slot while keeping
    /// both the subbar and its caret cleanly inside `containerWidth`.
    public static func subbarHorizontalLayout(
        containerWidth: CGFloat,
        mainBarWidth: CGFloat,
        subbarWidth: CGFloat,
        anchorXInMainBar: CGFloat,
        caretInset: CGFloat = 18
    ) -> CaptureSubbarHorizontalLayout {
        let effectiveContainer = max(containerWidth, max(mainBarWidth, subbarWidth))
        let mainLeft = (effectiveContainer - mainBarWidth) / 2
        let anchorInContainer = mainLeft + anchorXInMainBar

        let halfSubbar = subbarWidth / 2
        let minCenter = halfSubbar
        let maxCenter = max(minCenter, effectiveContainer - halfSubbar)
        let subbarCenter = min(max(anchorInContainer, minCenter), maxCenter)

        let subbarLeft = subbarCenter - halfSubbar
        let safeInset = min(caretInset, halfSubbar)
        let caretX = min(max(anchorInContainer - subbarLeft, safeInset), subbarWidth - safeInset)

        return CaptureSubbarHorizontalLayout(
            subbarOffsetX: subbarCenter - effectiveContainer / 2,
            caretXInSubbar: caretX
        )
    }
}
