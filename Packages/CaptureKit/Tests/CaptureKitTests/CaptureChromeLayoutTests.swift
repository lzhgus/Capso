import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("Capture chrome layout")
struct CaptureChromeLayoutTests {
    // MARK: - Unified toolbar placement (fork)

    @Test("Unified toolbar places below selection with upward caret when room exists")
    func unifiedPlacementBelow() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let selection = CGRect(x: 300, y: 260, width: 700, height: 420)
        let placement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 600, height: 92)
        )
        #expect(placement.edge == .below)
        #expect(placement.subbarPointsUp)
        #expect(placement.panelFrame.midX == selection.midX)
    }

    @Test("Unified toolbar flips above selection with downward caret near bottom edge")
    func unifiedPlacementFlipsAbove() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let selection = CGRect(x: 300, y: 30, width: 700, height: 420)
        let placement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 600, height: 92)
        )
        #expect(placement.edge == .above)
        #expect(!placement.subbarPointsUp)
        #expect(placement.panelFrame.minY > selection.maxY - 12)
    }

    @Test("Unified toolbar falls back inside bottom for full-height selection")
    func unifiedPlacementInsideBottom() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let selection = CGRect(x: 100, y: 20, width: 1200, height: 860)
        let placement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 600, height: 92)
        )
        #expect(placement.edge == .insideBottom)
        #expect(!placement.subbarPointsUp)
        #expect(placement.panelFrame.minY >= visible.minY + 12)
    }

    @Test("Subbar horizontal layout clamps bubble inside container and points caret at slot")
    func subbarHorizontalAlignment() {
        let layoutLeft = CaptureChromeLayout.subbarHorizontalLayout(
            containerWidth: 620,
            mainBarWidth: 620,
            subbarWidth: 420,
            anchorXInMainBar: 52
        )
        #expect(layoutLeft.subbarOffsetX == -100)
        #expect(layoutLeft.caretXInSubbar == 52)

        let layoutCenter = CaptureChromeLayout.subbarHorizontalLayout(
            containerWidth: 620,
            mainBarWidth: 620,
            subbarWidth: 420,
            anchorXInMainBar: 310
        )
        #expect(layoutCenter.subbarOffsetX == 0)
        #expect(layoutCenter.caretXInSubbar == 210)
    }

    @Test("Expanded height budget prevents 66-116pt bottom-band edge teleport when toggling subbar")
    func expandedHeightBudgetPreventsEdgeTeleport() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let selection = CGRect(x: 300, y: 84, width: 500, height: 320)
        let shadow = CGSize(width: 16, height: 18)

        let idlePlacement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 600, height: 44),
            shadowPadding: shadow,
            expandedContentHeight: 96
        )
        let openPlacement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 600, height: 96),
            shadowPadding: shadow,
            expandedContentHeight: 96,
            preferredEdge: idlePlacement.edge,
            lockEdge: true
        )

        #expect(idlePlacement.edge == .above)
        #expect(openPlacement.edge == .above)
        #expect(idlePlacement.panelFrame.minY == openPlacement.panelFrame.minY)
    }

    @Test("Live drag hysteresis prevents rapid edge-flip oscillation at threshold")
    func dragEdgeHysteresisPreventsOscillation() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shadow = CGSize(width: 16, height: 18)
        let content = CGSize(width: 600, height: 44)

        let flipped = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: CGRect(x: 300, y: 110, width: 500, height: 300),
            visibleFrame: visible,
            contentSize: content,
            shadowPadding: shadow,
            expandedContentHeight: 96,
            preferredEdge: .below,
            edgeHysteresis: 20
        )
        #expect(flipped.edge == .above)

        let jittered = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: CGRect(x: 300, y: 126, width: 500, height: 300),
            visibleFrame: visible,
            contentSize: content,
            shadowPadding: shadow,
            expandedContentHeight: 96,
            preferredEdge: flipped.edge,
            edgeHysteresis: 20
        )
        #expect(jittered.edge == .above)

        let recovered = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: CGRect(x: 300, y: 140, width: 500, height: 300),
            visibleFrame: visible,
            contentSize: content,
            shadowPadding: shadow,
            expandedContentHeight: 96,
            preferredEdge: jittered.edge,
            edgeHysteresis: 20
        )
        #expect(recovered.edge == .below)
    }

    @Test("Shadow padding is applied consistently to horizontal clamping and insideBottom")
    func consistentShadowPaddingClamping() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shadow = CGSize(width: 16, height: 18)
        let margin: CGFloat = 12

        let placement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: CGRect(x: 0, y: 0, width: 200, height: 900),
            visibleFrame: visible,
            contentSize: CGSize(width: 600, height: 44),
            shadowPadding: shadow,
            margin: margin,
            expandedContentHeight: 96
        )
        #expect(placement.edge == .insideBottom)
        #expect(placement.panelFrame.minX + shadow.width == visible.minX + margin)
        #expect(placement.panelFrame.minY + shadow.height == visible.minY + margin)
    }

    @Test("Wider subbar near screen edge preserves main bar screen X via mainBarLeadInContent")
    func widerSubbarPreservesMainBarScreenX() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shadow = CGSize(width: 16, height: 18)
        let selection = CGRect(x: 0, y: 300, width: 200, height: 300)

        let idle = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 580, height: 44),
            shadowPadding: shadow,
            expandedContentHeight: 96,
            mainBarWidth: 580
        )
        let wideSubbar = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 680, height: 96),
            shadowPadding: shadow,
            expandedContentHeight: 96,
            mainBarWidth: 580
        )

        let idleMainBarScreenX = idle.panelFrame.minX + shadow.width + idle.mainBarLeadInContent
        let wideMainBarScreenX = wideSubbar.panelFrame.minX + shadow.width + wideSubbar.mainBarLeadInContent
        #expect(idleMainBarScreenX == wideMainBarScreenX)

        let subbarLayout = CaptureChromeLayout.subbarHorizontalLayout(
            containerWidth: 680,
            mainBarWidth: 580,
            subbarWidth: 680,
            anchorXInMainBar: 87,
            mainBarLeftInContainer: wideSubbar.mainBarLeadInContent
        )
        #expect(subbarLayout.caretXInSubbar == 87)
    }

    @Test("Leading alignment pins main bar visual leading edge to selection minX across width changes")
    func leadingAlignmentPinsMainBarToSelectionMinX() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shadow = CGSize(width: 16, height: 18)
        let selection = CGRect(x: 240, y: 260, width: 640, height: 360)

        let stillPlacement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 780, height: 44),
            shadowPadding: shadow,
            expandedContentHeight: 96,
            mainBarWidth: 780,
            horizontalAlignment: .leading
        )
        let compactPlacement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 380, height: 44),
            shadowPadding: shadow,
            expandedContentHeight: 44,
            mainBarWidth: 380,
            horizontalAlignment: .leading
        )

        #expect(stillPlacement.edge == .below)
        #expect(compactPlacement.edge == .below)
        #expect(stillPlacement.panelFrame.minX + shadow.width == selection.minX)
        #expect(compactPlacement.panelFrame.minX + shadow.width == selection.minX)
    }

    @Test("Leading alignment clamps against right visible edge when bar extends past screen")
    func leadingAlignmentClampsAtRightEdge() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shadow = CGSize(width: 16, height: 18)
        let margin: CGFloat = 12
        let selection = CGRect(x: 920, y: 260, width: 420, height: 300)

        let placement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selection,
            visibleFrame: visible,
            contentSize: CGSize(width: 760, height: 44),
            shadowPadding: shadow,
            margin: margin,
            mainBarWidth: 760,
            horizontalAlignment: .leading
        )

        #expect(placement.panelFrame.minX + shadow.width == visible.maxX - margin - 760)
        #expect(placement.panelFrame.maxX - shadow.width == visible.maxX - margin)
    }
}
