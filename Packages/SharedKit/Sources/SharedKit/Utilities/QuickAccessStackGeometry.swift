import CoreGraphics

public enum QuickAccessStackGeometry {
    private static let edgeInset: CGFloat = 16
    private static let stackSpacing: CGFloat = 12

    public static func pageCapacity(visibleFrame: CGRect, windowSize: CGSize) -> Int {
        let grid = gridSize(visibleFrame: visibleFrame, windowSize: windowSize)
        return grid.rows * grid.columns
    }

    private static func gridSize(visibleFrame: CGRect, windowSize: CGSize) -> (rows: Int, columns: Int) {
        func count(_ space: CGFloat, _ extent: CGFloat) -> Int {
            max(1, Int((space - 2 * edgeInset + stackSpacing) / (extent + stackSpacing)))
        }
        return (count(visibleFrame.height, windowSize.height), count(visibleFrame.width, windowSize.width))
    }

    public static func frame(
        position: QuickAccessPosition,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        windowSize: CGSize,
        stackIndex: Int,
        stackCount: Int
    ) -> CGRect {
        precondition(stackCount > 0, "A Quick Access stack must contain at least one preview")
        precondition(stackIndex >= 0 && stackIndex < stackCount, "Stack index must be within the stack")

        let availableHeight = visibleFrame.height - 2 * edgeInset
        let columnStep = windowSize.width + stackSpacing
        let grid = gridSize(visibleFrame: visibleFrame, windowSize: windowSize)
        let rows = max(grid.rows, (stackCount + grid.columns - 1) / grid.columns)
        let columns = (stackCount + rows - 1) / rows
        let column = stackIndex / rows
        let row = stackIndex % rows
        let gaps = CGFloat(min(rows, stackCount) - 1)
        let fittedStep = max(0, availableHeight - windowSize.height) / max(1, gaps)
        let stackStep = min(windowSize.height + stackSpacing, fittedStep)
        let stackHeight = windowSize.height + gaps * stackStep
        let offset = CGFloat(column) * columnStep
        let centeredStackMinY = visibleFrame.midY - stackHeight / 2 - 48
        let boundedCenteredStackMinY = min(
            max(centeredStackMinY, visibleFrame.minY + edgeInset),
            visibleFrame.maxY - edgeInset - stackHeight
        )

        let origin: CGPoint = switch position {
        case .bottomLeft:
            CGPoint(
                x: visibleFrame.minX + edgeInset + offset,
                y: visibleFrame.minY + edgeInset + CGFloat(row) * stackStep
            )
        case .centerScreen:
            CGPoint(
                x: visibleFrame.midX - (windowSize.width + CGFloat(columns - 1) * columnStep) / 2 + offset,
                y: boundedCenteredStackMinY + CGFloat(row) * stackStep
            )
        case .bottomRight:
            CGPoint(
                x: visibleFrame.maxX - windowSize.width - edgeInset - offset,
                y: visibleFrame.minY + edgeInset + CGFloat(row) * stackStep
            )
        }

        return CGRect(origin: origin, size: windowSize)
    }

    /// Where a collapsed stack is tucked away: a strip along the bottom of the
    /// visible frame, in the stack's usual column.
    public static func collapsedFrame(
        position: QuickAccessPosition,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        windowSize: CGSize,
        peekHeight: CGFloat
    ) -> CGRect {
        let column = frame(
            position: position,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: windowSize,
            stackIndex: 0,
            stackCount: 1
        )
        return CGRect(x: column.minX, y: visibleFrame.minY, width: windowSize.width, height: peekHeight)
    }
}
