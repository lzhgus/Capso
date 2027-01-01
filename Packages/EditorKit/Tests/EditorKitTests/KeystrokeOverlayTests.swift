import CoreGraphics
import CoreImage
import EffectsKit
import Foundation
import Testing
@testable import EditorKit

private func key(_ time: TimeInterval, _ label: String, command: Bool = false) -> KeystrokeEvent {
    KeystrokeEvent(timestamp: time, label: label, isCommand: command)
}

@Suite("KeystrokeTimeline")
struct KeystrokeTimelineTests {
    private func text(_ events: [KeystrokeEvent], at time: TimeInterval, shortcutsOnly: Bool = false) -> String? {
        KeystrokeTimeline(events: events).activeDisplay(at: time, shortcutsOnly: shortcutsOnly)?.text
    }

    private func isClose(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 0.001 } ?? false }

    @Test("Events are sorted and empty labels left out")
    func sorting() {
        let timeline = KeystrokeTimeline(events: [key(2, "b"), key(1, "a"), key(1.5, "")])
        #expect(timeline.events.map(\.label) == ["a", "b"])
        #expect(KeystrokeTimeline(events: [key(1, "")]).isEmpty)
    }

    @Test("Typing is joined as it happens, until a gap of more than 0.9 s")
    func typing() {
        let events = [key(1, "h"), key(1.5, "i"), key(2.4, "!"), key(3.4, "x")]
        #expect(text(events, at: 1.2) == "h")
        #expect(text(events, at: 1.5) == "hi")
        #expect(text(events, at: 3.3) == "hi!")
        #expect(text(events, at: 3.5) == "x")
    }

    @Test("A shortcut stands alone")
    func shortcuts() {
        let events = [key(1, "a"), key(1.2, "⌘S", command: true), key(1.4, "⌘⇧P", command: true), key(1.6, "b")]
        for (time, expected) in [(1.1, "a"), (1.3, "⌘S"), (1.5, "⌘⇧P"), (1.7, "b")] {
            #expect(text(events, at: time) == expected)
        }
        let timeline = KeystrokeTimeline(events: events)
        #expect(timeline.activeDisplay(at: 1.3, shortcutsOnly: false)?.isCommand == true)
        #expect(timeline.activeDisplay(at: 1.7, shortcutsOnly: false)?.isCommand == false)
    }

    @Test("A group holds 12 keys")
    func longTyping() {
        let events = "abcdefghijklm".enumerated().map { key(1 + Double($0) * 0.1, String($1)) }
        #expect(text(events, at: 2.15) == "abcdefghijkl")
        #expect(text(events, at: 2.25) == "m")
    }

    @Test("Named keys are set apart from typing")
    func spacing() {
        #expect(text([key(1, "⇧H"), key(1.1, "i"), key(1.2, "F5"), key(1.3, "⌥←"), key(1.4, "x")], at: 1.5) == "⇧Hi F5 ⌥← x")
    }

    @Test("Showing only shortcuts leaves out typing, which then can't interrupt them")
    func shortcutsOnly() {
        let events = [key(1, "a"), key(2, "⌘C", command: true), key(2.5, "b")]
        #expect(text(events, at: 1.1, shortcutsOnly: true) == nil)
        #expect(text(events, at: 2.6, shortcutsOnly: true) == "⌘C")
        #expect(text(events, at: 2.6) == "b")

        let typing = KeystrokeTimeline(events: [key(1, "a")])
        #expect(typing.hasVisibleEvents(shortcutsOnly: false))
        #expect(!typing.hasVisibleEvents(shortcutsOnly: true))
        #expect(KeystrokeTimeline(events: events).hasVisibleEvents(shortcutsOnly: true))
        #expect(!KeystrokeTimeline(events: []).hasVisibleEvents(shortcutsOnly: false))
    }

    @Test("A group fades in, holds after its last key and fades out")
    func animation() {
        let timeline = KeystrokeTimeline(events: [key(1, "a"), key(1.5, "b")])
        func display(_ time: TimeInterval) -> ActiveKeystrokeDisplay? {
            timeline.activeDisplay(at: time, shortcutsOnly: false)
        }
        #expect(display(0.99) == nil)
        #expect(display(1)?.opacity == 0)
        #expect(isClose(display(1)?.scale, 0.94))
        #expect(isClose(display(1.05)?.opacity, 0.5))
        for time in [1.11, 1.5, 2.89] {
            #expect(isClose(display(time)?.opacity, 1))
            #expect(isClose(display(time)?.scale, 1))
        }
        #expect(isClose(display(2.9 + 0.175)?.opacity, 0.5))
        #expect(display(3.2)?.opacity ?? 1 < 0.2)
        #expect(display(3.251) == nil)
    }

    @Test("A fading group gives way to the next")
    func handover() {
        let events = [key(1, "⌘A", command: true), key(2.5, "⌘B", command: true)]
        #expect(text(events, at: 2.499) == "⌘A")
        #expect(text(events, at: 2.5) == "⌘B")
    }
}

@Suite("Keystroke overlay rendering")
struct KeystrokeOverlayRenderingTests {
    private struct Bitmap: Equatable {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        /// RGB at a point measured from the bottom left.
        subscript(x: CGFloat, y: CGFloat) -> [Int] {
            let offset = ((height - 1 - Int(y)) * width + Int(x)) * 4
            return bytes[offset..<offset + 3].map(Int.init)
        }

        func largestDifference(from other: Bitmap) -> Int {
            zip(bytes, other.bytes).map { abs(Int($0) - Int($1)) }.max() ?? 0
        }

        /// The area that differs noticeably from `other`, measured from the bottom left.
        func difference(from other: Bitmap) -> CGRect {
            var rect = CGRect.null
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    guard (0..<3).contains(where: { abs(Int(bytes[offset + $0]) - Int(other.bytes[offset + $0])) > 60 })
                    else { continue }
                    rect = rect.union(CGRect(x: x, y: height - 1 - y, width: 1, height: 1))
                }
            }
            return rect
        }
    }

    private let size = CGSize(width: 640, height: 360)
    private let shown = ActiveKeystrokeDisplay(text: "⌘⇧P", opacity: 1, scale: 1, isCommand: true)

    private func render(
        _ display: ActiveKeystrokeDisplay?, style: KeystrokeOverlayStyle = .default,
        background: BackgroundStyle = BackgroundStyle(enabled: false), zoom: FrameTransform = .identity,
        motionBlur: MotionBlurParameters = .none
    ) -> (bitmap: Bitmap, canvas: CGSize) {
        let compositor = FrameCompositor(sourceSize: size, backgroundStyle: background, outputScale: 1)
        let frame = CIImage(color: CIColor(red: 0, green: 1, blue: 0)).cropped(to: CGRect(origin: .zero, size: size))
        let image = compositor.compose(
            frame: frame, zoomTransform: zoom, cursorPosition: nil, cursorImage: nil, motionBlur: motionBlur,
            keystrokeDisplay: display, keystrokeStyle: style
        )
        let canvas = compositor.outputSize
        #expect(image.extent == CGRect(origin: .zero, size: canvas))
        let width = Int(canvas.width), height = Int(canvas.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        CIContext().render(
            image, toBitmap: &bytes, rowBytes: width * 4, bounds: CGRect(origin: .zero, size: canvas),
            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        )
        return (Bitmap(width: width, height: height, bytes: bytes), canvas)
    }

    private func badgeRect(_ style: KeystrokeOverlayStyle, canvas: CGSize) throws -> CGRect {
        let badge = try #require(KeystrokeOverlayRenderer().badge(text: shown.text, style: style, canvasSize: canvas))
        return CGRect(
            origin: KeystrokeOverlayRenderer.badgeOrigin(
                badgeSize: badge.size, canvasSize: canvas, position: style.position
            ),
            size: badge.size
        )
    }

    @Test("Each style has its own colour", arguments: KeystrokeOverlayAppearance.allCases)
    func appearances(appearance: KeystrokeOverlayAppearance) throws {
        let style = KeystrokeOverlayStyle(size: .large, appearance: appearance)
        let (bitmap, canvas) = render(shown, style: style)
        let rect = try badgeRect(style, canvas: canvas)
        // Between the border and the text.
        let fill = bitmap[rect.minX + rect.height * 0.2, rect.midY]
        switch appearance {
        case .dark: #expect(fill.allSatisfy { $0 < 130 }, "\(fill)")
        case .light: #expect(fill.allSatisfy { $0 > 200 }, "\(fill)")
        case .accent: #expect(fill[2] > 150 && fill[0] < 60, "\(fill)")
        }
    }

    @Test("The badge stays in its place and nowhere else", arguments: KeystrokeOverlayPosition.allCases)
    func positions(position: KeystrokeOverlayPosition) throws {
        let style = KeystrokeOverlayStyle(position: position)
        let (bitmap, canvas) = render(shown, style: style)
        let changed = bitmap.difference(from: render(nil).bitmap)
        let rect = try badgeRect(style, canvas: canvas)
        // Includes the darkest part of the shadow.
        #expect(rect.insetBy(dx: -8, dy: -8).contains(changed), "\(changed) \(rect)")
        #expect(changed.insetBy(dx: -2, dy: -2).contains(rect), "\(changed) \(rect)")
        #expect(CGRect(origin: .zero, size: canvas).insetBy(dx: 15, dy: 15).contains(rect))
        #expect((position == .topCenter) == (rect.midY > canvas.height / 2))
        switch position {
        case .bottomCenter, .topCenter: #expect(abs(rect.midX - canvas.width / 2) < 0.001)
        case .bottomLeft: #expect(rect.maxX < canvas.width / 2)
        case .bottomRight: #expect(rect.minX > canvas.width / 2)
        }
    }

    @Test("Neither zoom nor motion blur affects the badge")
    func zoom() {
        let zoomed = FrameTransform(scale: 2.5, translateX: 0.3, translateY: 0.7)
        let blur = MotionBlurParameters.compute(
            from: FrameTransform(scale: 1.5, translateX: 0.5, translateY: 0.5), to: zoomed, frameSize: size, level: .high
        )
        #expect(!blur.isZero)
        let plain = render(shown).bitmap
        #expect(render(shown, zoom: zoomed).bitmap == plain)
        // Blurring the recording underneath rounds its colour slightly.
        let difference = render(shown, zoom: zoomed, motionBlur: blur).bitmap.largestDifference(from: plain)
        #expect(difference <= 2, "\(difference)")
        #expect(plain != render(nil).bitmap)
    }

    @Test("On a portrait canvas the badge is centred at the bottom, over the background")
    func portrait() throws {
        var background = BackgroundStyle(enabled: true)
        background.aspectRatio = .vertical9x16
        let (bitmap, canvas) = render(shown, background: background)
        #expect(abs(canvas.width / canvas.height - 9.0 / 16) < 0.01)
        let changed = bitmap.difference(from: render(nil, background: background).bitmap)
        #expect(abs(changed.midX - canvas.width / 2) <= 2, "\(changed)")
        #expect(changed.minY > 0 && changed.maxY < canvas.height * 0.15, "\(changed)")
        let rect = try badgeRect(.default, canvas: canvas)
        #expect(abs(rect.minY - canvas.height * 0.055) < 0.001)
    }

    @Test("Halfway through a fade, colours are halfway between the badge and what's below")
    func fading() throws {
        let style = KeystrokeOverlayStyle(size: .large, appearance: .light)
        let rect = try badgeRect(style, canvas: size)
        func fill(_ opacity: Double) -> [Int] {
            let display = ActiveKeystrokeDisplay(text: shown.text, opacity: opacity, scale: 1, isCommand: true)
            return render(display, style: style).bitmap[rect.minX + rect.height * 0.2, rect.midY]
        }
        let none = fill(0), half = fill(0.5), full = fill(1)
        #expect(none == [0, 255, 0])
        for channel in 0..<3 {
            #expect(half[channel] >= min(none[channel], full[channel]) - 2, "\(none) \(half) \(full)")
            #expect(half[channel] <= max(none[channel], full[channel]) + 2, "\(none) \(half) \(full)")
        }
        #expect((60..<230).contains(half[0]), "\(half)")
    }

    @Test("Switched off, nothing is drawn")
    func disabled() {
        #expect(render(shown, style: KeystrokeOverlayStyle(enabled: false)).bitmap == render(nil).bitmap)
    }

    @Test("Long and tiny cases still fit the canvas", arguments: [
        CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920), CGSize(width: 3840, height: 2160),
        CGSize(width: 160, height: 120),
    ])
    func fits(canvas: CGSize) throws {
        let text = Array(repeating: "⌥⇧F12", count: 12).joined(separator: " ")
        for size in KeystrokeOverlaySize.allCases {
            let style = KeystrokeOverlayStyle(size: size)
            let badge = try #require(KeystrokeOverlayRenderer().badge(text: text, style: style, canvasSize: canvas))
            for position in KeystrokeOverlayPosition.allCases {
                let origin = KeystrokeOverlayRenderer.badgeOrigin(
                    badgeSize: badge.size, canvasSize: canvas, position: position
                )
                let rect = CGRect(origin: origin, size: badge.size)
                #expect(CGRect(origin: .zero, size: canvas).contains(rect), "\(size) \(rect)")
            }
        }
    }

    @Test("The badge grows with the canvas and the chosen size")
    func sizes() throws {
        func height(_ size: KeystrokeOverlaySize, _ canvas: CGSize) throws -> CGFloat {
            try #require(KeystrokeOverlayRenderer().badge(
                text: "⌘S", style: KeystrokeOverlayStyle(size: size), canvasSize: canvas
            )).size.height
        }
        let hd = CGSize(width: 1920, height: 1080)
        #expect(try height(.small, hd) < height(.medium, hd))
        #expect(try height(.medium, hd) < height(.large, hd))
        let ratio = try height(.small, CGSize(width: 3840, height: 2160)) / height(.small, hd)
        #expect(abs(ratio - 2) < 0.1)
    }

    @Test("Badges are reused, and only a few are kept")
    func cache() throws {
        let renderer = KeystrokeOverlayRenderer()
        let first = try #require(renderer.badge(text: "a", style: .default, canvasSize: size))
        let second = try #require(renderer.badge(text: "a", style: .default, canvasSize: size))
        #expect(first.image === second.image)
        for index in 0..<100 { _ = renderer.badge(text: "\(index)", style: .default, canvasSize: size) }
        #expect((1...32).contains(renderer.cachedBadgeCount))
    }
}

@Suite("RecordingProject keystrokes")
struct RecordingProjectKeystrokeTests {
    private let project = RecordingProject(
        sourceVideoURL: URL(fileURLWithPath: "/tmp/video.mov"),
        videoDuration: 10,
        videoSize: CGSize(width: 1920, height: 1080),
        recordingAreaSize: CGSize(width: 960, height: 540),
        keystrokeOverlay: KeystrokeOverlayStyle(
            enabled: false, shortcutsOnly: true, position: .topCenter, size: .large, appearance: .accent
        ),
        createdAt: Date(timeIntervalSinceReferenceDate: 0)
    )

    @Test("The keystroke style survives encoding")
    func roundTrip() throws {
        let data = try JSONEncoder().encode(project)
        #expect(try JSONDecoder().decode(RecordingProject.self, from: data) == project)
    }

    @Test("Older projects open with the default style")
    func legacyProject() throws {
        var json = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(project)) as? [String: Any]
        )
        json["keystrokeOverlay"] = nil
        let decoded = try JSONDecoder().decode(
            RecordingProject.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(decoded.keystrokeOverlay == .default)

        let partial = try JSONDecoder().decode(KeystrokeOverlayStyle.self, from: Data(#"{"size":"large"}"#.utf8))
        #expect(partial == KeystrokeOverlayStyle(size: .large))
    }
}

extension KeystrokeOverlayRenderingTests {
    @Test func shiftedLetterLooksLikeTypingOnlyInKeycapStyle() throws {
        let renderer = KeystrokeOverlayRenderer()
        func image(_ text: String, _ style: KeystrokeOverlayStyle) throws -> CIImage {
            try #require(renderer.badge(text: text, style: style, canvasSize: size)).image
        }
        #expect(try image("⇧A", .newProject) === image("A", .newProject))
        #expect(try image("⇧A", .default) !== image("A", .default))
        #expect(KeystrokeOverlayRenderer.keycaps("⌃⇧A", names: false) == ["⌃", "⇧", "A"])
    }

    @Test func keycapLayout() throws {
        let keys = KeystrokeOverlayRenderer.keycaps
        #expect(keys("⌃E", true) == ["⌃ control", "E"])
        #expect(keys("⌥⇧S", false) == ["⌥", "⇧", "S"])
        #expect(keys("⌘⇧4", true) == ["⌘ command", "⇧ shift", "4"])
        #expect(keys("F5", true) == ["F5"])
        #expect(keys("⇧⇤", true) == ["⇧ shift", "⇤"])
        #expect(keys("typing", true) == nil)
        let renderer = KeystrokeOverlayRenderer()
        var style = KeystrokeOverlayStyle.newProject
        style.extraScale = 1.3
        for canvas in [size, CGSize(width: 170, height: 330)] {
            let badge = try #require(renderer.badge(text: "⌃⌥⇧⌘PageDown", style: style, canvasSize: canvas))
            let caption = CaptionPlacement(position: .bottom, frame: CGRect(x: 0, y: 15, width: 120, height: 30))
            let origin = KeystrokeOverlayRenderer.badgeOrigin(badgeSize: badge.size, canvasSize: canvas,
                                                             position: style.position, avoiding: caption)
            #expect(origin.y > caption.frame.maxY)
            #expect(CGRect(origin: .zero, size: canvas).contains(CGRect(origin: origin, size: badge.size)))
        }
        let timeline = KeystrokeTimeline(events: [key(0, "⌘S", command: true)])
        let pressed = try #require(timeline.activeDisplay(at: 0.06, shortcutsOnly: false))
        let released = try #require(timeline.activeDisplay(at: 0.12, shortcutsOnly: false))
        #expect(pressed.press == 6)
        #expect(released.press == 0)
        let down = ActiveKeystrokeDisplay(text: released.text, opacity: 1, scale: 1, isCommand: true, press: 6)
        #expect(render(down, style: style).bitmap != render(released, style: style).bitmap)
        let animation = KeystrokeOverlayRenderer()
        for press in 0...6 {
            let display = ActiveKeystrokeDisplay(text: "⌘S", opacity: 1, scale: 1, isCommand: true, press: press)
            _ = animation.draw(display, style: style, over: .empty(), canvasSize: size)
        }
        #expect(animation.cachedBadgeCount == 1)
    }

    @Test func legacyAppearanceAndUnknownPresentation() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode(RecordingProject.self, from: VideoAnnotationTests.original)
        #expect(render(shown, style: old.keystrokeOverlay).bitmap == render(shown, style: .default).bitmap)
        let fresh = RecordingProject(sourceVideoURL: old.sourceVideoURL, videoDuration: 10,
                                     videoSize: size, recordingAreaSize: size)
        #expect(fresh.keystrokeOverlay.presentation == .keycaps)
        #expect(fresh.keystrokeOverlay.size == .large)
        let data = try JSONEncoder().encode(fresh)
        #expect(try JSONDecoder().decode(RecordingProject.self, from: data) == fresh)
        let unknown = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "keycaps", with: "future")
        let decoded = try JSONDecoder().decode(RecordingProject.self, from: Data(unknown.utf8))
        #expect(decoded.keystrokeOverlay.presentation == .classic)
    }
}
