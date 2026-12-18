import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("Capture chrome layout")
struct CaptureChromeLayoutTests {
    @Test("Annotation toolbar density follows available width")
    func annotationDensity() {
        #expect(CaptureChromeLayout.annotationDensity(for: 360) == .mini)
        #expect(CaptureChromeLayout.annotationDensity(for: 700) == .compact)
        #expect(CaptureChromeLayout.annotationDensity(for: 1_000) == .regular)
    }

    @Test("Density thresholds are stable at their boundaries")
    func densityBoundaries() {
        #expect(CaptureChromeLayout.annotationDensity(for: 479) == .mini)
        #expect(CaptureChromeLayout.annotationDensity(for: 480) == .compact)
        #expect(CaptureChromeLayout.annotationDensity(for: 999) == .compact)
        #expect(CaptureChromeLayout.annotationDensity(for: 1_000) == .regular)
    }

    @Test("Annotation toolbar height depends on density and overflow, not the active tool")
    func annotationToolbarHeight() {
        #expect(CaptureChromeLayout.annotationToolbarHeight(density: .mini, showsOverflow: false) == 58)
        #expect(CaptureChromeLayout.annotationToolbarHeight(density: .mini, showsOverflow: true) == 102)
        #expect(CaptureChromeLayout.annotationToolbarHeight(density: .compact, showsOverflow: false) == 58)
        #expect(CaptureChromeLayout.annotationToolbarHeight(density: .compact, showsOverflow: true) == 102)
        #expect(CaptureChromeLayout.annotationToolbarHeight(density: .regular, showsOverflow: false) == 58)
        #expect(CaptureChromeLayout.annotationToolbarHeight(density: .regular, showsOverflow: true) == 58)
    }

    @Test("Only regular density renders text effects inline")
    func inlineTextEffects() {
        #expect(!CaptureChromeLayout.showsInlineTextEffects(for: .mini))
        #expect(!CaptureChromeLayout.showsInlineTextEffects(for: .compact))
        #expect(CaptureChromeLayout.showsInlineTextEffects(for: .regular))
    }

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
}
