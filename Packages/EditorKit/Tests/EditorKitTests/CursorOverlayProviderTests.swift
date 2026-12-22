import Testing
import CoreImage
import Foundation
@testable import EditorKit
import EffectsKit

@Suite("CursorOverlayProvider")
struct CursorOverlayProviderTests {

    private func makeClicks() -> [CursorEvent] {
        [
            CursorEvent(timestamp: 2.0, x: 0.5, y: 0.5, type: .leftClick),
            CursorEvent(timestamp: 5.0, x: 0.3, y: 0.7, type: .rightClick),
        ]
    }

    @Test("No clicks returns scale 1.0")
    func noClicks() {
        let provider = CursorOverlayProvider(events: [])
        #expect(provider.clickScale(at: 3.0) == 1.0)
    }

    @Test("Far from any click returns scale 1.0")
    func farFromClick() {
        let provider = CursorOverlayProvider(events: makeClicks())
        #expect(provider.clickScale(at: 0.0) == 1.0)
        #expect(provider.clickScale(at: 10.0) == 1.0)
    }

    @Test("At exact click time returns minimum scale")
    func atClickTime() {
        let provider = CursorOverlayProvider(events: makeClicks())
        let scale = provider.clickScale(at: 2.0)
        #expect(scale < 1.0)
        #expect(scale >= 0.8)
    }

    @Test("Before click window returns 1.0")
    func beforeClick() {
        let provider = CursorOverlayProvider(events: makeClicks())
        #expect(provider.clickScale(at: 1.87) == 1.0)
    }

    @Test("During click shrink returns scale between 0.8 and 1.0")
    func duringClick() {
        let provider = CursorOverlayProvider(events: makeClicks())
        let scale = provider.clickScale(at: 2.05)
        #expect(scale >= 0.8)
        #expect(scale <= 1.0)
    }

    @Test("After click recovery returns scale 1.0")
    func afterClickRecovery() {
        let provider = CursorOverlayProvider(events: makeClicks())
        #expect(provider.clickScale(at: 2.2) == 1.0)
    }

    // MARK: - Idle hiding

    /// Moves every 50 ms during each range, nothing in between.
    private func moves(during ranges: [ClosedRange<Double>]) -> [CursorEvent] {
        ranges.flatMap { range in
            stride(from: range.lowerBound, through: range.upperBound, by: 0.05).map {
                CursorEvent(timestamp: $0, x: 0.5, y: 0.5, type: .move)
            }
        }
    }

    @Test("A pause of 1.5 s or more fades the cursor out and back in around it")
    func longPauseHides() {
        let provider = CursorOverlayProvider(events: moves(during: [0...2, 5...6]), hidesIdleCursor: true)
        #expect(provider.opacity(at: 1.0) == 1)
        #expect(provider.opacity(at: 2.05) == 1)
        let midFade = provider.opacity(at: 2.0 + 0.1 + 0.15)
        #expect(midFade > 0.4 && midFade < 0.6)
        #expect(provider.opacity(at: 3.5) == 0)
        #expect(provider.opacity(at: 4.85) > 0 && provider.opacity(at: 4.85) < 1)
        #expect(provider.opacity(at: 5.0) == 1)
    }

    @Test("Short pauses never hide the cursor")
    func shortPauseStaysVisible() {
        let provider = CursorOverlayProvider(events: moves(during: [0...2, 3.4...5]), hidesIdleCursor: true)
        for step in 0...100 {
            #expect(provider.opacity(at: Double(step) * 0.05) == 1)
        }
    }

    @Test("Typing while the mouse is still hides the cursor")
    func typingHides() {
        let keys = stride(from: 2.2, through: 4.5, by: 0.2).map { CursorEvent(timestamp: $0, x: 0.5, y: 0.5, type: .keyDown) }
        let provider = CursorOverlayProvider(events: moves(during: [0...2, 5...6]) + keys, hidesIdleCursor: true)
        #expect(provider.opacity(at: 3.5) == 0)
    }

    @Test("The cursor stays hidden after the last movement, and is always shown when the option is off")
    func endAndDisabled() {
        let events = moves(during: [0...2, 5...6])
        #expect(CursorOverlayProvider(events: events, hidesIdleCursor: true).opacity(at: 9) == 0)
        let off = CursorOverlayProvider(events: events, hidesIdleCursor: false)
        #expect(off.opacity(at: 3.5) == 1 && off.opacity(at: 9) == 1)
    }

    @Test("A hidden cursor is not drawn; a half-faded one is drawn at half alpha")
    func styledCursorAlpha() {
        let provider = CursorOverlayProvider(events: moves(during: [0...2, 5...6]), hidesIdleCursor: true)
        let white = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        #expect(provider.styledCursor(white, at: 3.5) == nil)
        let half = provider.styledCursor(white, at: 2.25)!
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(half, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 1, y: 1, width: 1, height: 1),
                           format: .RGBA8, colorSpace: nil)
        #expect(pixel[3] > 100 && pixel[3] < 155)
    }

    @Test("Stillness at the start of a recording, or typing only, also hides the cursor")
    func stillFromTheStart() {
        let lateStart = CursorOverlayProvider(events: moves(during: [4...6]), hidesIdleCursor: true)
        #expect(lateStart.opacity(at: 0) == 1)
        #expect(lateStart.opacity(at: 2) == 0)
        #expect(lateStart.opacity(at: 4) == 1)

        let keys = stride(from: 0.5, through: 5, by: 0.2).map { CursorEvent(timestamp: $0, x: 0.5, y: 0.5, type: .keyDown) }
        let typingOnly = CursorOverlayProvider(events: keys, hidesIdleCursor: true)
        #expect(typingOnly.opacity(at: 3) == 0)
    }

    // MARK: - Shape

    @Test("The shape at a time is the last one recorded by then")
    func shapeTimeline() {
        let changes: [(Double, CursorShape?)] = [
            (4, .arrow), (1, .iBeam), (1.5, nil), (2, .pointingHand), (3, nil), (6, .crosshair),
        ]
        let provider = CursorOverlayProvider(events: changes.map {
            CursorEvent(timestamp: $0.0, x: 0.5, y: 0.5, type: .move, shape: $0.1)
        })
        let expected: [(Double, CursorShape)] = [
            (0, .arrow), (0.99, .arrow), (1, .iBeam), (1.9, .iBeam), (2, .pointingHand), (3.5, .pointingHand),
            (4, .arrow), (5.9, .arrow), (6, .crosshair), (100, .crosshair),
        ]
        for (time, shape) in expected { #expect(provider.shape(at: time) == shape, "\(time)") }
    }

    @Test("Recordings without shapes always show the arrow")
    func noShapes() {
        let provider = CursorOverlayProvider(events: moves(during: [0...2]))
        for time in [0.0, 1, 5] { #expect(provider.shape(at: time) == .arrow) }
        #expect(CursorOverlayProvider(events: []).shape(at: 1) == .arrow)
    }

    @Test("The styled sprite follows the shape, with the click squeeze and idle fade")
    func styledSprite() throws {
        let events = [
            CursorEvent(timestamp: 0.5, x: 0.2, y: 0.5, type: .move, shape: .arrow),
            CursorEvent(timestamp: 1, x: 0.5, y: 0.5, type: .leftClick, shape: .pointingHand),
        ]
        let sprites = VectorCursorRenderer.makeBank(targetHeight: 40)
        let provider = CursorOverlayProvider(events: events, hidesIdleCursor: true)
        let arrow = try #require(provider.styledCursor(at: 0.6, sprites: sprites))
        #expect(arrow.hotspot == sprites.sprite(for: .arrow).hotspot)
        #expect(arrow.image.extent == sprites.sprite(for: .arrow).image.extent)
        let pressed = try #require(provider.styledCursor(at: 1, sprites: sprites))
        #expect(pressed.hotspot == sprites.sprite(for: .pointingHand).hotspot)
        #expect(abs(pressed.image.extent.height - 32) < 0.01)
        #expect(provider.styledCursor(at: 3, sprites: sprites) == nil)
    }

    @Test("A still cursor that changes shape stays hidden; one that moves doesn't")
    func shapeChangeWhileIdle() {
        for (x, opacity) in [(0.5, 0.0), (0.6, 1.0)] {
            let events = moves(during: [0...2, 8...9])
                + [CursorEvent(timestamp: 5, x: x, y: 0.5, type: .move, shape: .iBeam)]
            let provider = CursorOverlayProvider(events: events, hidesIdleCursor: true)
            #expect(provider.opacity(at: 5) == opacity)
            #expect(provider.shape(at: 5) == .iBeam)
        }
    }

    // MARK: - Click ripple

    private func clickHold(down: Double, up: Double?) -> [CursorEvent] {
        var events = [CursorEvent(timestamp: down, x: 0.5, y: 0.5, type: .leftClick),
                      CursorEvent(timestamp: down, x: 0.5, y: 0.5, type: .leftClick)]  // recorded twice
        if let up {
            events += [CursorEvent(timestamp: up, x: 0.5, y: 0.5, type: .mouseUp),
                       CursorEvent(timestamp: up, x: 0.5, y: 0.5, type: .mouseUp)]
        }
        return events
    }

    @Test("The ripple grows on press, holds while held, then widens and fades after release")
    func rippleTimeline() throws {
        let provider = CursorOverlayProvider(events: clickHold(down: 1.0, up: 2.0))
        #expect(provider.ripple(at: 0.9) == nil)
        let start = try #require(provider.ripple(at: 1.0))
        #expect(abs(start.radius - 0.6) < 1e-9 && start.opacity == 1)
        #expect(try #require(provider.ripple(at: 1.5)).radius == 1)
        #expect(try #require(provider.ripple(at: 1.99)).opacity == 1)
        let fading = try #require(provider.ripple(at: 2.1))
        #expect(fading.radius > 1.1 && fading.radius < 1.4)
        #expect(fading.opacity > 0.3 && fading.opacity < 0.7)
        #expect(provider.ripple(at: 2.25) == nil)
    }

    @Test("Without release events a click counts as a short press")
    func rippleWithoutRelease() throws {
        let provider = CursorOverlayProvider(events: clickHold(down: 1.0, up: nil))
        #expect(provider.ripple(at: 1.19) != nil)
        #expect(provider.ripple(at: 1.45) == nil)
    }

    @Test("The ripple image is centred on the origin and fades with the ripple")
    func rippleImage() throws {
        let provider = CursorOverlayProvider(events: clickHold(down: 1.0, up: 2.0))
        let image = try #require(provider.rippleImage(at: 1.5, fullRadius: 20))
        #expect(image.extent == CGRect(x: -20, y: -20, width: 40, height: 40))
        #expect(provider.rippleImage(at: 3, fullRadius: 20) == nil)
    }

    @Test("Presorted initializer and updatingHidesIdleCursor match unsorted initializer identically")
    func presortedAndHidesIdleToggleConsistency() {
        let chronological = moves(during: [0...2, 5...6]) + [
            CursorEvent(timestamp: 1.0, x: 0.4, y: 0.4, type: .leftClick),
            CursorEvent(timestamp: 1.4, x: 0.4, y: 0.4, type: .mouseUp),
            CursorEvent(timestamp: 3.0, x: 0.4, y: 0.4, type: .keyDown),
            CursorEvent(timestamp: 5.2, x: 0.6, y: 0.6, type: .rightClick),
        ]
        let shuffled = chronological.reversed().map { $0 }
        let sortedSnapshot = SortedCursorTelemetry(
            telemetry: CursorTelemetryData(
                recordingAreaWidth: 1280,
                recordingAreaHeight: 720,
                events: shuffled
            )
        )

        let baselineHidden = CursorOverlayProvider(events: shuffled, hidesIdleCursor: true)
        let baselineShown = CursorOverlayProvider(events: shuffled, hidesIdleCursor: false)

        let fromPresortedHidden = CursorOverlayProvider(sortedTelemetry: sortedSnapshot, hidesIdleCursor: true)
        let toggledShown = fromPresortedHidden.updatingHidesIdleCursor(false, sortedEvents: sortedSnapshot.events)
        let toggledBackHidden = toggledShown.updatingHidesIdleCursor(true, sortedEvents: sortedSnapshot.events)

        for step in 0...160 {
            let t = Double(step) * 0.05
            #expect(abs(fromPresortedHidden.clickScale(at: t) - baselineHidden.clickScale(at: t)) < 1e-12)
            #expect(abs(fromPresortedHidden.opacity(at: t) - baselineHidden.opacity(at: t)) < 1e-12)
            #expect(abs(toggledShown.clickScale(at: t) - baselineShown.clickScale(at: t)) < 1e-12)
            #expect(abs(toggledShown.opacity(at: t) - baselineShown.opacity(at: t)) < 1e-12)
            #expect(abs(toggledBackHidden.opacity(at: t) - baselineHidden.opacity(at: t)) < 1e-12)
            #expect(fromPresortedHidden.ripple(at: t)?.radius == baselineHidden.ripple(at: t)?.radius)
            #expect(fromPresortedHidden.ripple(at: t)?.opacity == baselineHidden.ripple(at: t)?.opacity)
            #expect(toggledShown.ripple(at: t)?.radius == baselineShown.ripple(at: t)?.radius)
        }
    }

    // MARK: - CursorStyleConfig tests

    @Test("CursorStyleConfig clamps scale to 1.0x..2.5x and scales styledCursor extent proportionally")
    func cursorStyleScaleClamping() throws {
        let baseCursor = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 20, height: 20))

        let tooSmall = CursorOverlayProvider(
            events: [],
            styleConfig: CursorStyleConfig(scale: 0.4)
        )
        #expect(abs(tooSmall.clampedCursorScale - 1.0) < 1e-9)

        let tooLarge = CursorOverlayProvider(
            events: [],
            styleConfig: CursorStyleConfig(scale: 5.0)
        )
        #expect(abs(tooLarge.clampedCursorScale - 2.5) < 1e-9)

        let midStyle = CursorOverlayProvider(
            events: [CursorEvent(timestamp: 1.0, x: 0.5, y: 0.5, type: .leftClick)],
            styleConfig: CursorStyleConfig(scale: 2.0)
        )
        let normalStyled = try #require(midStyle.styledCursor(baseCursor, at: 0.0))
        #expect(abs(normalStyled.extent.width - 40.0) < 0.5)
        #expect(abs(normalStyled.extent.height - 40.0) < 0.5)

        // During click squeeze at t=1.0, effectiveScale = 2.0 * 0.8 = 1.6
        #expect(abs(midStyle.effectiveScale(at: 1.0) - 1.6) < 1e-6)
        let clickedStyled = try #require(midStyle.styledCursor(baseCursor, at: 1.0))
        #expect(abs(clickedStyled.extent.width - 32.0) < 0.5)
    }

    @Test("All CursorPointerStyle themes render visible non-empty cursor graphics")
    func pointerThemesRenderVisibly() throws {
        let context = CIContext()
        let placeholder = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))

        for style in CursorPointerStyle.allCases {
            let config = CursorStyleConfig(scale: 1.5, pointerStyle: style)
            let provider = CursorOverlayProvider(events: [], styleConfig: config)

            let rendered = CursorOverlayProvider.renderPointerImage(style: style, pointSize: 32)
            #expect(rendered.extent.width >= 31 && rendered.extent.height >= 31)

            let styled = try #require(provider.styledCursor(placeholder, at: 0.0))
            #expect(styled.extent.width >= 47 && styled.extent.height >= 47)

            let width = Int(rendered.extent.width.rounded(.up))
            let height = Int(rendered.extent.height.rounded(.up))
            var bitmap = [UInt8](repeating: 0, count: width * height * 4)
            context.render(
                rendered,
                toBitmap: &bitmap,
                rowBytes: width * 4,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .RGBA8,
                colorSpace: nil
            )
            let opaquePixels = stride(from: 3, to: bitmap.count, by: 4).filter { bitmap[$0] > 32 }.count
            #expect(opaquePixels > 20, "Pointer style \(style.rawValue) produced too few visible pixels")
        }
    }

    @Test("CursorStyleConfig controls click ripple enablement, color, intensity, and default radius")
    func clickRippleStyleConfig() throws {
        let clicks = clickHold(down: 1.0, up: 2.0)

        // Disabled ripple
        let disabled = CursorOverlayProvider(
            events: clicks,
            styleConfig: CursorStyleConfig(clickRippleEnabled: false)
        )
        #expect(disabled.ripple(at: 1.5) == nil)
        #expect(disabled.rippleImage(at: 1.5, fullRadius: 20) == nil)
        #expect(disabled.rippleImage(at: 1.5) == nil)

        // Custom red ripple with high intensity and custom radius
        let redStyle = CursorStyleConfig(
            clickRippleEnabled: true,
            clickRippleColor: CodableColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0),
            clickRippleIntensity: 0.8,
            clickRippleRadius: 36.0
        )
        let redProvider = disabled.updatingStyleConfig(redStyle)

        let defaultRadiusImg = try #require(redProvider.rippleImage(at: 1.5))
        #expect(abs(defaultRadiusImg.extent.width - 72.0) < 0.5)

        // Sample center pixel to verify red channel dominates and alpha reflects 0.8 intensity (~204)
        var redPixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(
            defaultRadiusImg,
            toBitmap: &redPixel,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: nil
        )
        #expect(redPixel[0] > 180)
        #expect(redPixel[2] < 20)
        #expect(redPixel[3] > 180 && redPixel[3] < 225)

        // Lower intensity (0.2) produces visibly lower alpha
        let faintProvider = redProvider.updatingStyleConfig(
            CursorStyleConfig(
                clickRippleEnabled: true,
                clickRippleColor: CodableColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0),
                clickRippleIntensity: 0.2,
                clickRippleRadius: 36.0
            )
        )
        let faintImg = try #require(faintProvider.rippleImage(at: 1.5))
        var faintPixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(
            faintImg,
            toBitmap: &faintPixel,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: nil
        )
        #expect(faintPixel[3] < redPixel[3] / 2)
    }
}
