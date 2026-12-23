import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("Capture chrome layout")
struct CaptureChromeLayoutTests {
    private let visibleFrame = CGRect(x: 0, y: 80, width: 1440, height: 800)
    private let chromeSize = CGSize(width: 883, height: 92)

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

    // MARK: - Tool count

    @Test("Every tool is visible once the full bar fits")
    func allToolsVisible() {
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 883, totalTools: 12) == 12)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 2_536, totalTools: 12) == 12)
    }

    @Test("Narrow screens move tools into the menu one slot at a time")
    func toolsOverflow() {
        // The menu takes a slot itself, so the first overflow hides two tools.
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 882, totalTools: 12) == 10)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 850, totalTools: 12) == 10)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 849, totalTools: 12) == 9)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 817, totalTools: 12) == 9)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 816, totalTools: 12) == 8)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 619, totalTools: 12) == 3)
    }

    @Test("Tool count never drops below the minimum or exceeds the total")
    func toolCountBounds() {
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 100, totalTools: 12) == 3)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: -24, totalTools: 12) == 3)
        #expect(CaptureChromeLayout.visibleToolCount(availableWidth: 100, totalTools: 2) == 2)
    }

    @Test("The resulting bar fits the available width until the minimum is reached")
    func barFitsAvailableWidth() {
        for width in stride(from: CGFloat(619), through: 900, by: 1) {
            let count = CaptureChromeLayout.visibleToolCount(availableWidth: width, totalTools: 12)
            #expect(CaptureChromeLayout.mainBarWidth(visibleTools: count, totalTools: 12) <= width)
        }
    }

    @Test("Available width depends on the screen only")
    func availableWidth() {
        #expect(CaptureChromeLayout.availableWidth(visibleFrame: visibleFrame) == 1_416)
    }

    // MARK: - Placement

    @Test("Goes below the selection and centers on it")
    func below() {
        let placement = place(CGRect(x: 500, y: 400, width: 400, height: 200))
        #expect(placement.edge == .below)
        #expect(placement.frame == CGRect(x: 258.5, y: 298, width: 883, height: 92))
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

        // A selection reaching under the Dock must not drag the panel with it.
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
