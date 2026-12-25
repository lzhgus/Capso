import CoreGraphics
import Testing
@testable import SharedKit

@Suite("ScrollCaptureOverlayPlacement")
struct ScrollCaptureOverlayPlacementTests {
    /// Mimics a 1440×900 display with a 70pt Dock along the bottom.
    private let visibleFrame = CGRect(x: 0, y: 70, width: 1_440, height: 800)
    private let controlsSize = CGSize(width: 300, height: 52)

    @Test("Controls sit below the selection when there is room above the Dock")
    func controlsPreferBelowWhenSpaceAllows() {
        let selection = CGRect(x: 200, y: 300, width: 800, height: 400)

        let frame = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame,
            controlsSize: controlsSize
        )

        #expect(frame == CGRect(x: 450, y: 238, width: 300, height: 52))
        #expect(frame.minY >= visibleFrame.minY)
    }

    @Test("Controls flip above the selection when the Dock would cover them")
    func controlsFlipAboveNearDock() {
        // Selection bottom edge is just above the Dock; below-placement would
        // land inside the Dock exclusion zone (y < 70).
        let selection = CGRect(x: 200, y: 90, width: 800, height: 500)

        let frame = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame,
            controlsSize: controlsSize
        )

        #expect(frame.origin == CGPoint(x: 450, y: 600))
        #expect(frame.minY >= visibleFrame.minY)
        #expect(frame.maxY <= visibleFrame.maxY)
    }

    @Test("Controls stay inside the visible frame when the selection is full height")
    func controlsStayInsideWhenSelectionFillsHeight() {
        let selection = CGRect(x: 100, y: 70, width: 1_200, height: 800)

        let frame = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame,
            controlsSize: controlsSize
        )

        #expect(frame.minX >= visibleFrame.minX)
        #expect(frame.maxX <= visibleFrame.maxX)
        #expect(frame.minY >= visibleFrame.minY)
        #expect(frame.maxY <= visibleFrame.maxY)
    }

    @Test("Controls X is clamped when the selection is near the screen edge")
    func controlsXIsClampedNearEdge() {
        let selection = CGRect(x: 0, y: 300, width: 120, height: 200)

        let frame = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame,
            controlsSize: controlsSize
        )

        #expect(frame.minX == visibleFrame.minX + ScrollCaptureOverlayPlacement.defaultMargin)
        #expect(frame.maxX <= visibleFrame.maxX)
    }

    @Test("Subtitle controls avoid the bottom of a full-height video but prefer empty space outside it")
    func subtitleControlsAvoidSubtitles() {
        let full = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: visibleFrame, visibleFrame: visibleFrame, preferTopInside: true
        )
        #expect(full.maxY == visibleFrame.maxY - ScrollCaptureOverlayPlacement.defaultMargin)
        let selection = visibleFrame.insetBy(dx: 120, dy: 110)
        let windowed = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection, visibleFrame: visibleFrame, preferTopInside: true
        )
        #expect(windowed.maxY < selection.minY)
    }

    @Test("Preview prefers the left side of the selection")
    func previewPrefersLeft() {
        let selection = CGRect(x: 400, y: 200, width: 600, height: 500)

        let frame = ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame
        )

        #expect(frame == CGRect(x: 208, y: 250, width: 180, height: 400))
    }

    @Test("Preview falls back to the right when the left side is blocked")
    func previewFallsBackToRight() {
        let selection = CGRect(x: 20, y: 200, width: 600, height: 500)

        let frame = ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame
        )

        #expect(frame?.origin.x == 632)
        #expect(frame?.width == 180)
    }

    @Test("Preview is omitted when neither side fits")
    func previewOmittedWhenNoSideFits() {
        let selection = CGRect(x: 8, y: 200, width: 1_424, height: 500)

        let frame = ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame
        )

        #expect(frame == nil)
    }

    @Test("The preview beside a short selection clears the controls above or below it", arguments: [85, 360])
    func shortSelection(y: Int) throws {
        let selection = CGRect(x: 620, y: y, width: 120, height: 48)
        let controls = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection, visibleFrame: visibleFrame,
            controlsSize: CGSize(width: 600, height: 70)
        )
        let preview = try #require(ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: selection, visibleFrame: visibleFrame, avoiding: controls, minimumHeight: 216
        ))
        #expect(preview.height == 216)
        #expect(visibleFrame.contains(preview))
        #expect(!preview.intersects(controls))
        #expect(!preview.intersects(selection))
    }

    @Test("Opt-in preview fits on a small secondary display", arguments: [true, false])
    func fullScreenPreview(preferTop: Bool) throws {
        let screen = CGRect(x: -480, y: -180, width: 480, height: 350)
        let controls = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: screen, visibleFrame: screen,
            controlsSize: CGSize(width: 420, height: 70), preferTopInside: preferTop
        )
        let preview = try #require(ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: screen, visibleFrame: screen, avoiding: controls, allowInset: true
        ))
        #expect(screen.contains(preview))
        #expect(preview.width == 180)
        #expect(preview.height == 252)
        #expect(!preview.intersects(controls))
    }

    @Test("The preview stays hidden when the controls use all available space")
    func noPreviewSpace() {
        #expect(ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: visibleFrame, visibleFrame: visibleFrame, avoiding: visibleFrame, allowInset: true
        ) == nil)
        #expect(ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: .zero, visibleFrame: .zero, allowInset: true
        ) == nil)
    }

    @Test("Leading alignment pins controls minX to selection minX across width changes and clamps at screen edges")
    func controlsLeadingAlignmentMatchesSelectionMinX() {
        let selection = CGRect(x: 240, y: 300, width: 640, height: 360)
        let readyFrame = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame,
            controlsSize: CGSize(width: 440, height: 44),
            margin: ScrollCaptureOverlayPlacement.unifiedDockMargin,
            horizontalAlignment: .leading
        )
        let capturingFrame = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection,
            visibleFrame: visibleFrame,
            controlsSize: CGSize(width: 360, height: 44),
            margin: ScrollCaptureOverlayPlacement.unifiedDockMargin,
            horizontalAlignment: .leading
        )

        #expect(readyFrame.minX == selection.minX)
        #expect(capturingFrame.minX == selection.minX)
        #expect(readyFrame.maxY == selection.minY - ScrollCaptureOverlayPlacement.defaultControlsGap)
        #expect(capturingFrame.maxY == readyFrame.maxY)

        let rightEdgeSelection = CGRect(x: 1_200, y: 300, width: 200, height: 300)
        let clamped = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: rightEdgeSelection,
            visibleFrame: visibleFrame,
            controlsSize: CGSize(width: 440, height: 44),
            margin: ScrollCaptureOverlayPlacement.unifiedDockMargin,
            horizontalAlignment: .leading
        )
        #expect(clamped.maxX == visibleFrame.maxX - ScrollCaptureOverlayPlacement.unifiedDockMargin)
    }
}
