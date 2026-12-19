import CoreGraphics
import Testing
@testable import SharedKit

@Suite("QuickAccessStackGeometry")
struct QuickAccessStackGeometryTests {
    private let screenFrame = CGRect(x: 100, y: 50, width: 1200, height: 800)
    private let visibleFrame = CGRect(x: 100, y: 90, width: 1160, height: 740)
    private let previewSize = CGSize(width: 288, height: 200)

    @Test("Every full preview page fits on its display with no overlap")
    func pageCapacity() {
        for size in [CGSize(width: 640, height: 400), CGSize(width: 900, height: 630), visibleFrame.size] {
            let visible = CGRect(origin: CGPoint(x: -1250, y: 42), size: size)
            let count = QuickAccessStackGeometry.pageCapacity(visibleFrame: visible, windowSize: previewSize)
            #expect(count > 0)
            for position in [QuickAccessPosition.bottomLeft, .centerScreen, .bottomRight] {
                var frames: [CGRect] = []
                for index in 0..<count {
                    let frame = QuickAccessStackGeometry.frame(
                        position: position, screenFrame: visible, visibleFrame: visible,
                        windowSize: previewSize, stackIndex: index, stackCount: count
                    )
                    #expect(visible.contains(frame))
                    #expect(!frames.contains { $0.intersects(frame) })
                    frames.append(frame)
                }
            }
        }
    }

    @Test("A single center-screen preview sits below the visible center")
    func singlePreviewSitsBelowVisibleCenter() {
        let frame = QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 0,
            stackCount: 1
        )

        #expect(frame.midX == visibleFrame.midX)
        #expect(frame.midY == visibleFrame.midY - 48)
    }

    @Test("A two-preview stack is centered as a group")
    func twoPreviewStackIsCentered() {
        let firstFrame = QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 0,
            stackCount: 2
        )
        let secondFrame = QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 1,
            stackCount: 2
        )

        let stackMidY = (firstFrame.minY + secondFrame.maxY) / 2
        #expect(firstFrame.midX == visibleFrame.midX)
        #expect(secondFrame.midX == visibleFrame.midX)
        #expect(stackMidY == visibleFrame.midY - 48)
        #expect(secondFrame.minY - firstFrame.maxY == 12)
    }

    @Test("Corner stacks retain their edge inset and bottom-up ordering")
    func bottomCornerPlacement() {
        let leftFrame = QuickAccessStackGeometry.frame(
            position: .bottomLeft,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 1,
            stackCount: 2
        )
        let rightFrame = QuickAccessStackGeometry.frame(
            position: .bottomRight,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 0,
            stackCount: 2
        )

        #expect(leftFrame.minX == visibleFrame.minX + 16)
        #expect(leftFrame.minY == visibleFrame.minY + previewSize.height + 28)
        #expect(rightFrame.maxX == visibleFrame.maxX - 16)
        #expect(rightFrame.minY == visibleFrame.minY + 16)
    }

    @Test("Five cards fit on a short destination display in every position", arguments: QuickAccessPosition.allCases)
    func shortDisplayKeepsWholeStackVisible(position: QuickAccessPosition) {
        let shortDisplay = CGRect(x: -1_200, y: -760, width: 1_200, height: 720)
        let frames = (0..<5).map { index in
            QuickAccessStackGeometry.frame(
                position: position,
                screenFrame: shortDisplay,
                visibleFrame: shortDisplay,
                windowSize: previewSize,
                stackIndex: index,
                stackCount: 5
            )
        }

        #expect(frames.allSatisfy { shortDisplay.insetBy(dx: 16, dy: 16).contains($0) })
        #expect(frames[0].minY < frames[1].minY && frames[1].minY < frames[2].minY)
        #expect(frames[3].minY == frames[0].minY)
        #expect(frames[4].minY == frames[1].minY)
        for (index, frame) in frames.enumerated() {
            #expect(!frames.dropFirst(index + 1).contains(where: { frame.intersects($0) }))
        }
    }

    @Test("The pointer can move a stack to a display above or left of the primary display")
    func followsPointerAcrossOffsetDisplays() {
        let displays: [(id: CGDirectDisplayID, frame: CGRect)] = [
            (1, CGRect(x: 0, y: 0, width: 1_200, height: 800)),
            (2, CGRect(x: 20, y: 800, width: 1_000, height: 600)),
            (3, CGRect(x: -1_000, y: -100, width: 1_000, height: 700)),
        ]
        #expect(QuickAccessStackGeometry.destinationDisplayID(
            for: CGPoint(x: 100, y: 1_000), displays: displays, currentDisplayIDs: [1, 3]
        ) == 2)
        #expect(QuickAccessStackGeometry.destinationDisplayID(
            for: CGPoint(x: -100, y: 100), displays: displays, currentDisplayIDs: [1, 2]
        ) == 3)
        #expect(QuickAccessStackGeometry.destinationDisplayID(
            for: CGPoint(x: 100, y: 100), displays: displays, currentDisplayIDs: [1, 1]
        ) == nil)
        #expect(QuickAccessStackGeometry.destinationDisplayID(
            for: CGPoint(x: -100, y: 900), displays: displays, currentDisplayIDs: [1, 2]
        ) == nil)
    }
}
