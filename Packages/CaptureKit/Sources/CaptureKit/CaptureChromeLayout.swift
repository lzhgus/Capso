import CoreGraphics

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
    /// Leading X offset of the main bar inside the content area (`panelFrame` inset by `shadowPadding`),
    /// keeping the main bar anchored on screen when a wider subbar causes horizontal edge clamping.
    public let mainBarLeadInContent: CGFloat

    public init(
        edge: CaptureToolbarEdge,
        panelFrame: CGRect,
        subbarPointsUp: Bool,
        mainBarLeadInContent: CGFloat = 0
    ) {
        self.edge = edge
        self.panelFrame = panelFrame
        self.subbarPointsUp = subbarPointsUp
        self.mainBarLeadInContent = mainBarLeadInContent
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

/// The side of the selection the All-in-One tool panel is attached to.
public enum ChromeEdge: Sendable, Equatable {
    case below
    case above
    /// Neither side has room (near-fullscreen selection): overlaid on the selection's bottom.
    case insideBottom
}

public struct ChromePlacement: Sendable, Equatable {
    public let frame: CGRect
    public let edge: ChromeEdge

    public init(frame: CGRect, edge: ChromeEdge) {
        self.frame = frame
        self.edge = edge
    }

    /// The options row sits on the side of the main bar that faces away from the selection.
    public var optionsRowAboveMainBar: Bool { edge == .above }
}

/// Layout rules for the single All-in-One tool panel. Rects use a bottom-left origin.
public enum CaptureChromeLayout {
    public static let screenMargin: CGFloat = 12
    public static let mainBarHeight: CGFloat = 48
    public static let optionsRowHeight: CGFloat = 44
    /// Width of the main bar with every annotation tool visible.
    public static let fullMainBarWidth: CGFloat = 813
    /// Width of the main bar without annotation tools, for a live (not frozen) selection.
    public static let actionsOnlyBarWidth: CGFloat = 300
    /// One tool button plus its spacing. The "More tools" menu takes one slot as well.
    public static let toolSlotWidth: CGFloat = 33
    public static let minimumVisibleTools = 3

    public static func availableWidth(visibleFrame: CGRect) -> CGFloat {
        visibleFrame.width - screenMargin * 2
    }

    /// How many tools stay in the main bar; the rest move, last first, into "More tools".
    public static func visibleToolCount(availableWidth: CGFloat, totalTools: Int) -> Int {
        guard availableWidth < fullMainBarWidth else { return totalTools }
        let missingSlots = Int(((fullMainBarWidth - availableWidth) / toolSlotWidth).rounded(.up))
        return min(totalTools, max(minimumVisibleTools, totalTools - missingSlots - 1))
    }

    public static func mainBarWidth(visibleTools: Int, totalTools: Int) -> CGFloat {
        guard visibleTools < totalTools else { return fullMainBarWidth }
        return fullMainBarWidth - CGFloat(totalTools - visibleTools - 1) * toolSlotWidth
    }

    /// Places the panel below the selection, else above it, else inside its bottom edge.
    ///
    /// `previousEdge` is kept while it still fits, so the panel doesn't jump between sides
    /// during a drag. `aboveGap` overrides `gap` above the selection, where the size label sits.
    public static func chromePlacement(
        selection: CGRect,
        visibleFrame: CGRect,
        chromeSize: CGSize,
        previousEdge: ChromeEdge? = nil,
        gap: CGFloat = 10,
        margin: CGFloat = screenMargin,
        aboveGap: CGFloat? = nil
    ) -> ChromePlacement {
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - margin - chromeSize.width)
        let x = min(max(selection.midX - chromeSize.width / 2, minX), maxX)

        func placement(_ edge: ChromeEdge) -> ChromePlacement {
            let y: CGFloat
            switch edge {
            case .below:
                y = selection.minY - gap - chromeSize.height
            case .above:
                y = selection.maxY + (aboveGap ?? gap)
            case .insideBottom:
                y = min(
                    max(selection.minY, visibleFrame.minY) + margin,
                    visibleFrame.maxY - chromeSize.height
                )
            }
            return ChromePlacement(
                frame: CGRect(origin: CGPoint(x: x, y: y), size: chromeSize),
                edge: edge
            )
        }

        let preferredEdges: [ChromeEdge] = previousEdge == .above ? [.above, .below] : [.below, .above]
        for edge in preferredEdges {
            let candidate = placement(edge)
            if candidate.frame.minY >= visibleFrame.minY, candidate.frame.maxY <= visibleFrame.maxY {
                return candidate
            }
        }
        return placement(.insideBottom)
    }

    /// Computes the AppKit screen frame and vertical orientation for the unified
    /// single-rail toolbar + optional anchored subbar panel.
    ///
    /// - Parameters:
    ///   - expandedContentHeight: Optional full-height budget (with subbar open) used for
    ///     deciding `.below` vs `.above` so opening/closing a tool subbar does not teleport
    ///     the toolbar across the selection in the bottom margin band.
    ///   - mainBarWidth: Width of the main bar row so it stays screen-anchored horizontally
    ///     even when a wider subbar clamps against `visibleFrame` edges.
    ///   - preferredEdge: Previously chosen edge used for vertical drag hysteresis or locking.
    ///   - edgeHysteresis: Extra clearance (in points) required before flipping back to a
    ///     previously vacated edge during live drag.
    ///   - lockEdge: When true and `preferredEdge` is non-nil, preserves `preferredEdge`
    ///     so interactive subbar toggles never flip edges under the cursor.
    public static func unifiedToolbarPlacement(
        selectionRect: CGRect,
        visibleFrame: CGRect,
        contentSize: CGSize,
        shadowPadding: CGSize = CGSize(width: 14, height: 12),
        selectionGap: CGFloat = 10,
        margin: CGFloat = 12,
        expandedContentHeight: CGFloat? = nil,
        mainBarWidth: CGFloat? = nil,
        preferredEdge: CaptureToolbarEdge? = nil,
        edgeHysteresis: CGFloat = 0,
        lockEdge: Bool = false
    ) -> CaptureUnifiedToolbarPlacement {
        let maxVisualWidth = max(1, visibleFrame.width - margin * 2)
        let maxVisualHeight = max(1, visibleFrame.height - margin * 2)
        let visualWidth = min(ceil(contentSize.width), maxVisualWidth)
        let visualHeight = min(ceil(contentSize.height), maxVisualHeight)
        let panelWidth = visualWidth + shadowPadding.width * 2
        let panelHeight = visualHeight + shadowPadding.height * 2

        // Clamp visual chrome (not transparent shadow padding) against visibleFrame + margin.
        let minVisualX = visibleFrame.minX + margin
        let maxVisualX = max(minVisualX, visibleFrame.maxX - margin - visualWidth)

        let resolvedMainWidth = min(ceil(mainBarWidth ?? visualWidth), visualWidth)
        let maxMainVisualX = max(minVisualX, visibleFrame.maxX - margin - resolvedMainWidth)
        let mainVisualX = min(max(selectionRect.midX - resolvedMainWidth / 2, minVisualX), maxMainVisualX)

        let panelVisualX: CGFloat
        if visualWidth > resolvedMainWidth {
            let idealPanelVisualX = mainVisualX - (visualWidth - resolvedMainWidth) / 2
            panelVisualX = min(max(idealPanelVisualX, minVisualX), maxVisualX)
        } else {
            panelVisualX = min(max(selectionRect.midX - visualWidth / 2, minVisualX), maxVisualX)
        }

        let x = (panelVisualX - shadowPadding.width).rounded()
        let maxLead = max(0, visualWidth - resolvedMainWidth)
        let mainBarLeadInContent = min(
            max(0, mainVisualX.rounded() - (x + shadowPadding.width)),
            maxLead
        )

        let edgeDecisionHeight = max(visualHeight, ceil(expandedContentHeight ?? visualHeight))
        let belowSpace = selectionRect.minY - visibleFrame.minY
        let aboveSpace = visibleFrame.maxY - selectionRect.maxY
        let requiredSpace = margin + selectionGap + edgeDecisionHeight
        let hysteresis = max(0, edgeHysteresis)

        let edge: CaptureToolbarEdge
        if lockEdge, let preferredEdge {
            edge = preferredEdge
        } else if let preferredEdge, hysteresis > 0 {
            switch preferredEdge {
            case .below:
                if belowSpace >= requiredSpace {
                    edge = .below
                } else if aboveSpace >= requiredSpace {
                    edge = .above
                } else {
                    edge = .insideBottom
                }
            case .above:
                if belowSpace >= requiredSpace + hysteresis {
                    edge = .below
                } else if aboveSpace >= requiredSpace {
                    edge = .above
                } else {
                    edge = .insideBottom
                }
            case .insideBottom:
                if belowSpace >= requiredSpace + hysteresis {
                    edge = .below
                } else if aboveSpace >= requiredSpace + hysteresis {
                    edge = .above
                } else {
                    edge = .insideBottom
                }
            }
        } else {
            if belowSpace >= requiredSpace {
                edge = .below
            } else if aboveSpace >= requiredSpace {
                edge = .above
            } else {
                edge = .insideBottom
            }
        }

        // Visual chrome starts `shadowPadding.height` inside the panel, so offset
        // by shadowPadding.height to keep the visible gap/margin consistent on all edges.
        let y: CGFloat
        let subbarPointsUp: Bool
        switch edge {
        case .below:
            y = (selectionRect.minY - selectionGap - panelHeight + shadowPadding.height).rounded()
            subbarPointsUp = true
        case .above:
            y = (selectionRect.maxY + selectionGap - shadowPadding.height).rounded()
            subbarPointsUp = false
        case .insideBottom:
            let minInsideY = visibleFrame.minY + margin - shadowPadding.height
            let maxInsideY = max(minInsideY, visibleFrame.maxY - margin + shadowPadding.height - panelHeight)
            y = min(max(selectionRect.minY + margin - shadowPadding.height, minInsideY), maxInsideY).rounded()
            subbarPointsUp = false
        }

        return CaptureUnifiedToolbarPlacement(
            edge: edge,
            panelFrame: CGRect(x: x, y: y, width: panelWidth, height: panelHeight),
            subbarPointsUp: subbarPointsUp,
            mainBarLeadInContent: mainBarLeadInContent
        )
    }

    /// Aligns the caret subbar horizontally under the active tool slot while keeping
    /// both the subbar and its caret cleanly inside `containerWidth`.
    public static func subbarHorizontalLayout(
        containerWidth: CGFloat,
        mainBarWidth: CGFloat,
        subbarWidth: CGFloat,
        anchorXInMainBar: CGFloat,
        mainBarLeftInContainer: CGFloat? = nil,
        caretInset: CGFloat = 18
    ) -> CaptureSubbarHorizontalLayout {
        let effectiveContainer = max(containerWidth, max(mainBarWidth, subbarWidth))
        let mainLeft = mainBarLeftInContainer ?? (effectiveContainer - mainBarWidth) / 2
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
