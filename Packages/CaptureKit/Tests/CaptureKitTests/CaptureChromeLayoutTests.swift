import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("Capture chrome layout")
struct CaptureChromeLayoutTests {
    private let visibleFrame = CGRect(x: 0, y: 80, width: 1440, height: 800)
    private let chromeSize = CGSize(width: 847, height: 92)

    private func place(
        _ selection: CGRect,
        in frame: CGRect? = nil,
        previousEdge: ChromeEdge? = nil
    ) -> ChromePlacement {
        CaptureChromeLayout.chromePlacement(
            selection: selection,
            visibleFrame: frame ?? visibleFrame,
            chromeSize: chromeSize,
            previousEdge: previousEdge,
            gap: 10,
            margin: 12
        )
    }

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

    // MARK: - Tool count & single-panel placement (upstream)

    @Test("Every tool is visible once the full bar fits")
    func allToolsVisible() {
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 847, totalTools: 12) == 12)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 2_536, totalTools: 12) == 12)
    }

    @Test("Narrow screens move tools into the menu one slot at a time")
    func toolsOverflow() {
        // The menu takes a slot itself, so the first overflow hides two tools.
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 846, totalTools: 12) == 10)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 814, totalTools: 12) == 10)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 813, totalTools: 12) == 9)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 781, totalTools: 12) == 9)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 780, totalTools: 12) == 8)
    }

    @Test("Tool count never drops below the minimum or exceeds the total")
    func toolCountBounds() {
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 100, totalTools: 12) == 3)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: -24, totalTools: 12) == 3)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 100, totalTools: 2) == 2)
    }

    @Test("The resulting bar fits the available width until the minimum is reached")
    func barFitsAvailableWidth() {
        for width in stride(from: CGFloat(590), through: 900, by: 1) {
            let count = CaptureChromeLayout.visibleToolCount(availableWidth: width, totalTools: 12)
            #expect(CaptureChromeLayout.mainBarWidth(visibleTools: count, totalTools: 12) <= width)
        }
    }

    @Test("Available width depends on the screen only")
    func availableWidth() {
        #expect(CaptureChromeLayout.availableWidth(visibleFrame: visibleFrame) == 1_416)
    }

    @Test("Goes below the selection and centers on it")
    func below() {
        let placement = place(CGRect(x: 500, y: 400, width: 400, height: 200))
        #expect(placement.edge == .below)
        #expect(placement.frame == CGRect(x: 276.5, y: 298, width: 847, height: 92))
        #expect(!placement.optionsRowAboveMainBar)
    }

    @Test("Flips above when there is no room below")
    func above() {
        let placement = place(CGRect(x: 500, y: 150, width: 400, height: 200))
        #expect(placement.edge == .above)
        #expect(placement.frame.minY == 360)
        #expect(placement.optionsRowAboveMainBar)
    }

    @Test("Above can keep extra distance for the size label")
    func aboveGap() {
        let placement = CaptureChromeLayout.chromePlacement(
            selection: CGRect(x: 500, y: 150, width: 400, height: 200),
            visibleFrame: visibleFrame,
            chromeSize: chromeSize,
            aboveGap: 40
        )
        #expect(placement.frame.minY == 390)
    }

    @Test("Near-fullscreen selections keep the panel inside their bottom edge")
    func insideBottom() {
        let inset = place(CGRect(x: 20, y: 100, width: 1400, height: 760))
        #expect(inset.edge == .insideBottom)
        #expect(inset.frame.minY == 112)
        #expect(!inset.optionsRowAboveMainBar)

        let fullscreen = place(CGRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(fullscreen.edge == .insideBottom)
        #expect(fullscreen.frame.minY == 92)
        #expect(visibleFrame.contains(fullscreen.frame))
    }

    @Test("Stays inside the left and right margins")
    func horizontalClamping() {
        #expect(place(CGRect(x: 0, y: 400, width: 100, height: 100)).frame.minX == 12)
        #expect(place(CGRect(x: 1_340, y: 400, width: 100, height: 100)).frame.maxX == 1_428)
    }

    @Test("Works on a secondary screen with a negative origin")
    func secondaryScreen() {
        let frame = CGRect(x: -1_920, y: -200, width: 1_920, height: 1_055)
        let placement = place(CGRect(x: -1_900, y: 300, width: 100, height: 100), in: frame)
        #expect(placement.edge == .below)
        #expect(placement.frame.minX == -1_908)
    }

    @Test("Keeps the previous side while it still fits")
    func hysteresis() {
        let bothFit = CGRect(x: 500, y: 400, width: 400, height: 200)
        #expect(place(bothFit, previousEdge: .above).edge == .above)
        #expect(place(bothFit, previousEdge: .below).edge == .below)
        #expect(place(bothFit, previousEdge: .insideBottom).edge == .below)
    }

    @Test("Leaves the previous side as soon as it no longer fits")
    func hysteresisEnds() {
        #expect(place(CGRect(x: 500, y: 600, width: 400, height: 200), previousEdge: .above).edge == .below)
        #expect(place(CGRect(x: 500, y: 150, width: 400, height: 200), previousEdge: .below).edge == .above)
    }
}
