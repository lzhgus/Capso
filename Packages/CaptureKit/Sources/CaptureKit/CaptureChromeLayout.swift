import CoreGraphics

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
}
