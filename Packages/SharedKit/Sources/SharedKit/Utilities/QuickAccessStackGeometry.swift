import CoreGraphics

public enum QuickAccessStackGeometry {
    private static let edgeInset: CGFloat = 16
    private static let stackSpacing: CGFloat = 12

    public static func destinationDisplayID(
        for pointer: CGPoint,
        displays: [(id: CGDirectDisplayID, frame: CGRect)],
        currentDisplayIDs: [CGDirectDisplayID]
    ) -> CGDirectDisplayID? {
        guard let display = displays.first(where: { $0.frame.contains(pointer) }),
              currentDisplayIDs.contains(where: { $0 != display.id }) else { return nil }
        return display.id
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

        // A moved stack can gather cards from several displays. Let cards
        // overlap on short displays so the last card can't spill off the screen.
        let gaps = CGFloat(stackCount - 1)
        let availableHeight = visibleFrame.height - 2 * edgeInset
        let fittedStep = max(0, availableHeight - windowSize.height) / max(1, gaps)
        let stackStep = min(windowSize.height + stackSpacing, fittedStep)
        let stackHeight = windowSize.height + gaps * stackStep
        let centeredStackMinY = visibleFrame.midY - stackHeight / 2 - 48
        let boundedCenteredStackMinY = min(
            max(centeredStackMinY, visibleFrame.minY + edgeInset),
            visibleFrame.maxY - edgeInset - stackHeight
        )

        let origin: CGPoint = switch position {
        case .bottomLeft:
            CGPoint(
                x: visibleFrame.minX + edgeInset,
                y: visibleFrame.minY + edgeInset + CGFloat(stackIndex) * stackStep
            )
        case .centerScreen:
            CGPoint(
                x: visibleFrame.midX - windowSize.width / 2,
                y: boundedCenteredStackMinY + CGFloat(stackIndex) * stackStep
            )
        case .bottomRight:
            CGPoint(
                x: visibleFrame.maxX - windowSize.width - edgeInset,
                y: visibleFrame.minY + edgeInset + CGFloat(stackIndex) * stackStep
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
