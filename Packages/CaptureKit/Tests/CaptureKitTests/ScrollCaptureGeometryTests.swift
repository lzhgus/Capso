import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("ScrollCaptureGeometry")
struct ScrollCaptureGeometryTests {
    /// 1440×900 display with a 70pt Dock along the bottom and a 25pt menu bar.
    private let screenFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
    private let visibleFrame = CGRect(x: 0, y: 70, width: 1_440, height: 805)

    @Test("Selection overlapping the Dock is cropped above the Dock")
    func clampsBottomEdgeAboveDock() {
        let selection = CGRect(x: 100, y: 0, width: 800, height: 600)

        let clamped = ScrollCaptureGeometry.clampedScreenLocalSelection(
            selectionRect: selection,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame
        )

        #expect(clamped == CGRect(x: 100, y: 70, width: 800, height: 530))
    }

    @Test("Selection fully inside the visible frame is unchanged")
    func leavesInBoundsSelectionUnchanged() {
        let selection = CGRect(x: 200, y: 120, width: 700, height: 400)

        let clamped = ScrollCaptureGeometry.clampedScreenLocalSelection(
            selectionRect: selection,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame
        )

        #expect(clamped == selection)
    }

    @Test("Selection only covering the Dock is rejected")
    func rejectsDockOnlySelection() {
        let selection = CGRect(x: 0, y: 0, width: 1_440, height: 60)

        let clamped = ScrollCaptureGeometry.clampedScreenLocalSelection(
            selectionRect: selection,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame
        )

        #expect(clamped.isNull || clamped.isEmpty)
    }

    @Test("Top-left conversion flips Y against the full screen height")
    func topLeftConversionUsesScreenHeight() {
        let selection = CGRect(x: 100, y: 70, width: 800, height: 530)

        let topLeft = ScrollCaptureGeometry.topLeftCaptureRect(
            screenLocalSelection: selection,
            screenHeight: screenFrame.height
        )

        #expect(topLeft == CGRect(x: 100, y: 300, width: 800, height: 530))
    }

    @Test("Border stroke sits strictly outside selectionRect without inward overlap or outer clipping")
    func borderLayoutKeepsStrokeOutsideSelection() {
        let selection = CGRect(x: 120, y: 180, width: 500, height: 340)
        let lineWidth: CGFloat = 2.5
        let outerMargin: CGFloat = 0.5

        let layout = ScrollCaptureGeometry.borderLayout(
            selectionRect: selection,
            lineWidth: lineWidth,
            outerMargin: outerMargin
        )

        // Window expands by lineWidth + outerMargin = 3pt on every side.
        #expect(layout.windowFrame == selection.insetBy(dx: -3.0, dy: -3.0))

        // Stroke path inset = lineWidth/2 + outerMargin = 1.75pt from window bounds.
        let halfStroke = lineWidth / 2
        let strokeInnerEdgeInWindow = layout.strokeRect.insetBy(dx: halfStroke, dy: halfStroke)
        let strokeInnerEdgeInScreen = strokeInnerEdgeInWindow.offsetBy(
            dx: layout.windowFrame.minX,
            dy: layout.windowFrame.minY
        )
        #expect(strokeInnerEdgeInScreen == selection)

        // Outer edge of the stroke stays inside window bounds with outerMargin headroom.
        let strokeOuterEdgeInWindow = layout.strokeRect.insetBy(dx: -halfStroke, dy: -halfStroke)
        let windowBounds = CGRect(origin: .zero, size: layout.windowFrame.size)
        #expect(windowBounds.contains(strokeOuterEdgeInWindow))
        #expect(strokeOuterEdgeInWindow.minX == outerMargin)
        #expect(strokeOuterEdgeInWindow.minY == outerMargin)
    }
}
