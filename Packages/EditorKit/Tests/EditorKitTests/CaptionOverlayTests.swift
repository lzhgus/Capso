import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import EditorKit

private func cue(_ start: TimeInterval, _ end: TimeInterval, _ text: String) -> CaptionCue {
    CaptionCue(startTime: start, endTime: end, text: text)
}

private func expect(
    _ cues: [CaptionCue], _ expected: [(start: Double, end: Double, text: String)],
    sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(cues.map(\.text) == expected.map(\.text), sourceLocation: sourceLocation)
    for (cue, expected) in zip(cues, expected) {
        #expect(abs(cue.startTime - expected.start) < 0.0005, "\(cue)", sourceLocation: sourceLocation)
        #expect(abs(cue.endTime - expected.end) < 0.0005, "\(cue)", sourceLocation: sourceLocation)
    }
}

@Suite("SubtitleFileCodec")
struct SubtitleFileCodecTests {
    @Test("SubRip, with a byte order mark and Windows line endings")
    func srt() {
        let file = "\u{FEFF}1\r\n00:00:01,500 --> 00:00:03,200\r\nHello\r\n你好\r\n\r\n2\r\n01:02:03,004 --> 01:02:05,000\r\nBye\r\n"
        expect(SubtitleFileCodec.parse(file), [(1.5, 3.2, "Hello\n你好"), (3723.004, 3725, "Bye")])
    }

    @Test("WebVTT, with short times, settings, notes and styles")
    func vtt() {
        let file = """
        \u{FEFF}WEBVTT - Title

        STYLE
        ::cue { color: white }

        NOTE a comment

        intro
        00:00:01.500 --> 00:00:03.200 align:center position:50%
        <v Ann>Tom &amp; <c.yellow>Jerry</c></v>

        01:02.500 --> 01:04.000
        <00:01:03.000>Second
        """
        expect(SubtitleFileCodec.parse(file), [(1.5, 3.2, "Tom & Jerry"), (62.5, 64, "Second")])
    }

    @Test("Formatting is removed, other angle brackets stay")
    func tags() {
        let file = """
        1
        00:00:01,000 --> 00:00:02,000
        {\\an8}<i>One</i> <B>two</B> <u>three</u>
        <font color="#ffffff">a < b</font> Array<Int>
        """
        expect(SubtitleFileCodec.parse(file), [(1, 2, "One two three\na < b Array<Int>")])
    }

    @Test("Invalid cues are skipped and the rest sorted")
    func invalid() {
        let file = """
        garbage
        1
        00:00:09,000 --> 00:00:10,000
        Last
        2
        00:00:05,000 --> 00:00:04,000
        Backwards

        3
        00:00:05,000 --> 00:00:06,000
        <i></i>

        4
        00:99:05,000 --> xx
        Bad time

        5
        00:00:01,000 --> 00:00:02,000
        2024
        """
        // A number is only taken for the next cue's when that cue follows at once.
        expect(SubtitleFileCodec.parse(file), [(1, 2, "2024"), (9, 10, "Last")])
        #expect(SubtitleFileCodec.parse("").isEmpty)
    }

    @Test("SubRip output")
    func writeSRT() {
        let cues = [cue(3661.0004, 3662.25, "B"), cue(1.5, 3.2, "A\n\n二"), cue(4, 4, "x"), cue(5, 6, " \n")]
        #expect(SubtitleFileCodec.serialize(cues, format: .srt) == """
        1
        00:00:01,500 --> 00:00:03,200
        A
        二

        2
        01:01:01,000 --> 01:01:02,250
        B


        """)
    }

    @Test("WebVTT output")
    func writeVTT() {
        #expect(SubtitleFileCodec.serialize([cue(59.9996, 61, "a < b & c")], format: .vtt) == """
        WEBVTT

        00:01:00.000 --> 00:01:01.000
        a &lt; b &amp; c


        """)
        #expect(SubtitleFileCodec.serialize([], format: .vtt) == "WEBVTT\n\n")
    }

    @Test("Both formats survive a round trip", arguments: [SubtitleFormat.srt, .vtt])
    func roundTrip(format: SubtitleFormat) {
        let file = SubtitleFileCodec.serialize([cue(1.234, 2.5, "Hi & <bye>\n二行"), cue(3, 4.001, "&lt;")], format: format)
        expect(SubtitleFileCodec.parse(file), [(1.234, 2.5, "Hi & <bye>\n二行"), (3, 4.001, "&lt;")])
    }

    private func remap(
        _ cues: [CaptionCue], trims: [ClosedRange<Double>] = [], speeds: [(ClosedRange<Double>, Double)] = []
    ) -> [CaptionCue] {
        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/video.mov"), videoDuration: 10,
            videoSize: CGSize(width: 640, height: 360), recordingAreaSize: CGSize(width: 640, height: 360),
            trimRegions: trims.map { TrimRegion(startTime: $0.lowerBound, endTime: $0.upperBound) }
        )
        project.effectSegments = speeds.map {
            RecordingEffectSegment(
                startTime: $0.lowerBound, endTime: $0.upperBound, payload: .speed(SpeedEffectPayload(rate: $1))
            )
        }
        return SubtitleFileCodec.remapForExport(cues, speedMap: project.speedMap)
    }

    @Test("Trimming both ends shifts, shortens and drops cues")
    func remapTrims() {
        let cues = [cue(0, 1, "gone"), cue(1.5, 3, "head"), cue(4, 5, "middle"), cue(7, 9, "tail"), cue(8, 12, "late")]
        expect(remap(cues, trims: [0...2, 8...10]), [(0, 1, "head"), (2, 3, "middle"), (5, 6, "tail")])
    }

    @Test("A cut drops the cues inside it and joins the rest of those around it")
    func remapCut() {
        let cues = [cue(1, 2, "before"), cue(3, 7, "across"), cue(4.2, 5.8, "inside"), cue(5, 7, "end"), cue(8, 9, "after")]
        let remapped = remap(cues, trims: [4...6])
        expect(remapped, [(1, 2, "before"), (3, 5, "across"), (4, 5, "end"), (6, 7, "after")])
        #expect(remapped.map(\.id) == [0, 1, 3, 4].map { cues[$0].id })
    }

    @Test("Speed changes scale the times")
    func remapSpeed() {
        let cues = [cue(1, 2, "normal"), cue(3, 5, "fast"), cue(5, 8, "into slow"), cue(9, 10, "end")]
        // 0–2 s at 1×, 2–6 s at 2× and 6–8 s at 0.5×.
        expect(remap(cues, speeds: [(2...6, 2), (6...8, 0.5)]), [
            (1, 2, "normal"), (2.5, 3.5, "fast"), (3.5, 8, "into slow"), (9, 10, "end"),
        ])
        expect(remap(cues, trims: [0...1], speeds: [(2...6, 2)]), [
            (0, 1, "normal"), (1.5, 2.5, "fast"), (2.5, 5, "into slow"), (6, 7, "end"),
        ])
    }
}

@Suite("CaptionTimeline")
struct CaptionTimelineTests {
    @Test("Cues show from their start until just before their end")
    func active() {
        let timeline = CaptionTimeline(cues: [cue(4, 6, "b"), cue(1, 2, "a"), cue(5, 5.5, "c"), cue(7, 7, "x"), cue(8, 9, " ")])
        #expect(timeline.cues.map(\.text) == ["a", "b", "c"])
        let expected: [(Double, String?)] = [
            (0.9, nil), (1, "a"), (1.99, "a"), (2, nil), (4.5, "b"), (5, "c"), (5.5, "b"), (6, nil), (8.5, nil),
        ]
        for (time, text) in expected { #expect(timeline.activeCue(at: time)?.text == text, "\(time)") }
        #expect(CaptionTimeline(cues: [cue(1, 2, "\n")]).isEmpty)
    }
}

@Suite("Caption rendering")
struct CaptionRenderingTests {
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

        /// The area whose pixels satisfy `condition`, measured from the bottom left.
        func area(where condition: (_ pixel: ArraySlice<UInt8>, _ offset: Int) -> Bool) -> CGRect {
            var rect = CGRect.null
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    guard condition(bytes[offset..<offset + 3], offset) else { continue }
                    rect = rect.union(CGRect(x: x, y: height - 1 - y, width: 1, height: 1))
                }
            }
            return rect
        }

        func difference(from other: Bitmap) -> CGRect {
            area { pixel, offset in
                zip(pixel, other.bytes[offset..<offset + 3]).contains { abs(Int($0) - Int($1)) > 60 }
            }
        }

        func count(where condition: ([Int]) -> Bool) -> Int {
            stride(from: 0, to: bytes.count, by: 4).filter { condition(bytes[$0..<$0 + 3].map(Int.init)) }.count
        }
    }

    private let size = CGSize(width: 640, height: 360)
    private let long = "The quick brown fox jumps over the lazy dog while everyone else keeps recording their screen"

    private func render(
        _ text: String?, style: CaptionStyle = .default, color: CIColor = CIColor(red: 0, green: 1, blue: 0),
        background: BackgroundStyle = BackgroundStyle(enabled: false), zoom: FrameTransform = .identity,
        motionBlur: MotionBlurParameters = .none, keystroke: ActiveKeystrokeDisplay? = nil,
        keystrokeStyle: KeystrokeOverlayStyle = .default
    ) -> (bitmap: Bitmap, canvas: CGSize) {
        let compositor = FrameCompositor(sourceSize: size, backgroundStyle: background, outputScale: 1)
        let image = compositor.compose(
            frame: CIImage(color: color).cropped(to: CGRect(origin: .zero, size: size)),
            zoomTransform: zoom, cursorPosition: nil, cursorImage: nil, motionBlur: motionBlur,
            keystrokeDisplay: keystroke, keystrokeStyle: keystrokeStyle, captionText: text, captionStyle: style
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

    private func frame(_ text: String, _ style: CaptionStyle = .default, canvas: CGSize) throws -> CGRect {
        let badge = try #require(CaptionOverlayRenderer().badge(text: text, style: style, canvasSize: canvas))
        return CGRect(
            origin: CaptionOverlayRenderer.badgeOrigin(
                badgeSize: badge.size, canvasSize: canvas, position: style.position
            ),
            size: badge.size
        )
    }

    @Test("Panels have their own colour", arguments: [CaptionAppearance.pill, .light])
    func panels(appearance: CaptionAppearance) throws {
        let style = CaptionStyle(size: .large, appearance: appearance)
        let rect = try frame("Hello", style, canvas: size)
        let fill = render("Hello", style: style).bitmap[rect.minX + 5, rect.midY]
        #expect(fill.allSatisfy { appearance == .pill ? $0 < 130 : $0 > 200 }, "\(fill)")
    }

    @Test("Outlined text is readable on white and on black")
    func outline() throws {
        let style = CaptionStyle(size: .large, appearance: .outline)
        let rect = try frame("Hello", style, canvas: size)
        for level in [0.0, 1.0] {
            let bitmap = render("Hello", style: style, color: CIColor(red: level, green: level, blue: level)).bitmap
            let reference = render(nil, color: CIColor(red: level, green: level, blue: level)).bitmap
            // There's no panel behind it.
            let corner = bitmap[rect.minX + 1, rect.maxY - 1]
            #expect(corner.allSatisfy { abs($0 - Int(level * 255)) < 40 }, "\(corner)")
            #expect(!bitmap.difference(from: reference).isNull)
        }
        // The outline mustn't eat into the letters, which are the same as those on a panel.
        func whitePixels(_ appearance: CaptionAppearance) -> Int {
            render("Hello", style: CaptionStyle(size: .large, appearance: appearance)).bitmap
                .count { $0.allSatisfy { $0 > 240 } }
        }
        let outlined = whitePixels(.outline), plain = whitePixels(.pill)
        #expect(plain > 0 && Double(outlined) >= Double(plain) * 0.9, "\(outlined) \(plain)")
        let dark = render("Hello", style: style).bitmap.count { $0.allSatisfy { $0 < 60 } }
        #expect(dark > 40, "\(dark)")
    }

    @Test("The caption stays in its place and nowhere else", arguments: CaptionPosition.allCases)
    func positions(position: CaptionPosition) throws {
        let style = CaptionStyle(position: position)
        let (bitmap, canvas) = render("Hello", style: style)
        let changed = bitmap.difference(from: render(nil).bitmap)
        let rect = try frame("Hello", style, canvas: canvas)
        #expect(rect.insetBy(dx: -8, dy: -8).contains(changed), "\(changed) \(rect)")
        #expect(changed.insetBy(dx: -2, dy: -2).contains(rect), "\(changed) \(rect)")
        #expect(abs(rect.midX - canvas.width / 2) < 0.001)
        let margin = position == .bottom ? rect.minY : canvas.height - rect.maxY
        #expect(abs(margin - max(20, canvas.height * 0.065)) < 0.001)
    }

    @Test("Captions grow with the chosen size and the canvas", arguments: CaptionAppearance.allCases)
    func sizes(appearance: CaptionAppearance) throws {
        func height(_ size: CaptionSize, _ canvas: CGSize) throws -> CGFloat {
            try frame("Hello", CaptionStyle(size: size, appearance: appearance), canvas: canvas).height
        }
        for canvas in [CGSize(width: 1280, height: 720), CGSize(width: 1080, height: 1920), CGSize(width: 1080, height: 1080)] {
            #expect(try height(.small, canvas) < height(.medium, canvas))
            #expect(try height(.medium, canvas) < height(.large, canvas))
        }
        let ratio = try height(.small, CGSize(width: 3840, height: 2160)) / height(.small, CGSize(width: 1920, height: 1080))
        #expect(abs(ratio - 2) < 0.1)
    }

    @Test("Long text wraps, up to three lines", arguments: CaptionAppearance.allCases)
    func wrapping(appearance: CaptionAppearance) throws {
        let style = CaptionStyle(size: .large, appearance: appearance)
        let portrait = CGSize(width: 1080, height: 1920)
        func lines(_ text: String, _ canvas: CGSize) throws -> Int {
            try #require(CaptionOverlayRenderer().badge(text: text, style: style, canvasSize: canvas)).lineCount
        }
        #expect(try lines("Hello", portrait) == 1)
        #expect(try lines("Hello\n你好", portrait) == 2)
        #expect(try (2...3).contains(lines(long, portrait)))
        let huge = Array(repeating: long, count: 10).joined(separator: " ")
        #expect(try lines(huge, portrait) == 3)
        #expect(try lines("1\n2\n3\n4\n5", portrait) == 3)

        let texts = [long, huge, String(repeating: "字", count: 300), String(repeating: "W", count: 300), "1\n2\n3\n4"]
        for canvas in [portrait, size, CGSize(width: 3840, height: 2160), CGSize(width: 160, height: 120), CGSize(width: 64, height: 48)] {
            for text in texts {
                for position in CaptionPosition.allCases {
                    var style = style
                    style.position = position
                    let rect = try frame(text, style, canvas: canvas)
                    #expect(CGRect(origin: .zero, size: canvas).contains(rect), "\(canvas) \(rect)")
                    #expect(canvas.width < 160 || rect.width <= canvas.width * 0.84 + 2, "\(canvas) \(rect)")
                }
            }
        }
    }

    @Test("Each line is centred")
    func alignment() throws {
        let bitmap = render("A much longer first line\nHi", style: CaptionStyle(size: .large)).bitmap
        let rect = try frame("A much longer first line\nHi", CaptionStyle(size: .large), canvas: size)
        for range in [rect.minY + 4..<rect.midY, rect.midY..<rect.maxY - 4] {
            var columns: [Int] = []
            for x in Int(rect.minX) + 4..<Int(rect.maxX) - 4 {
                let isText = stride(from: range.lowerBound, to: range.upperBound, by: 1).contains { y in
                    bitmap[CGFloat(x), y].allSatisfy { $0 > 200 }
                }
                if isText { columns.append(x) }
            }
            let first = try #require(columns.first), last = try #require(columns.last)
            #expect(abs(CGFloat(first + last) / 2 - size.width / 2) < 4, "\(first) \(last)")
        }
    }

    @Test("Neither zoom nor motion blur affects the caption")
    func zoom() {
        let zoomed = FrameTransform(scale: 2.5, translateX: 0.3, translateY: 0.7)
        let blur = MotionBlurParameters.compute(
            from: FrameTransform(scale: 1.5, translateX: 0.5, translateY: 0.5), to: zoomed, frameSize: size, level: .high
        )
        #expect(!blur.isZero)
        let plain = render("Hello").bitmap
        #expect(render("Hello", zoom: zoomed).bitmap == plain)
        // Blurring the recording underneath rounds its colour slightly.
        let difference = render("Hello", zoom: zoomed, motionBlur: blur).bitmap.largestDifference(from: plain)
        #expect(difference <= 2, "\(difference)")
        #expect(plain != render(nil).bitmap)
    }

    @Test("On a portrait canvas the caption is centred at the bottom, over the background")
    func portrait() throws {
        var background = BackgroundStyle(enabled: true)
        background.aspectRatio = .vertical9x16
        let (bitmap, canvas) = render("Hello", background: background)
        #expect(abs(canvas.width / canvas.height - 9.0 / 16) < 0.01)
        let changed = bitmap.difference(from: render(nil, background: background).bitmap)
        #expect(abs(changed.midX - canvas.width / 2) <= 2, "\(changed)")
        #expect(changed.minY > canvas.height * 0.05 && changed.maxY < canvas.height * 0.15, "\(changed)")
    }

    @Test("Keystrokes make room for a caption along the same edge", arguments: [
        CGSize(width: 640, height: 360), CGSize(width: 3840, height: 2160), CGSize(width: 1080, height: 1920),
    ])
    func keystrokes(canvas: CGSize) throws {
        for position in KeystrokeOverlayPosition.allCases {
            let badge = try #require(KeystrokeOverlayRenderer().badge(
                text: "⌘⇧P", style: KeystrokeOverlayStyle(position: position), canvasSize: canvas
            ))
            let usual = KeystrokeOverlayRenderer.badgeOrigin(badgeSize: badge.size, canvasSize: canvas, position: position)
            for captionPosition in CaptionPosition.allCases {
                let caption = CaptionPlacement(
                    position: captionPosition,
                    frame: try frame(long, CaptionStyle(position: captionPosition), canvas: canvas)
                )
                let origin = KeystrokeOverlayRenderer.badgeOrigin(
                    badgeSize: badge.size, canvasSize: canvas, position: position, avoiding: caption
                )
                let rect = CGRect(origin: origin, size: badge.size)
                #expect(!rect.insetBy(dx: 0, dy: -11.9).intersects(caption.frame), "\(rect) \(caption.frame)")
                #expect(CGRect(origin: .zero, size: canvas).contains(rect))
                let sharesEdge = (captionPosition == .top) == (position == .topCenter)
                #expect((origin != usual) == sharesEdge)
            }
        }
    }

    @Test("A caption and a keystroke badge are both drawn in full")
    func keystrokesInFrame() throws {
        let shown = ActiveKeystrokeDisplay(text: "⌘⇧P", opacity: 1, scale: 1, isCommand: true)
        let none = render(nil).bitmap
        let both = render("Hello", keystroke: shown).bitmap
        let caption = try frame("Hello", canvas: size)
        // Below the gap, the picture is exactly that of the caption alone.
        let captionOnly = render("Hello").bitmap
        for y in stride(from: caption.minY + 1, to: caption.maxY, by: 1) {
            #expect(both[caption.midX, y] == captionOnly[caption.midX, y])
        }
        let badge = try #require(KeystrokeOverlayRenderer().badge(text: "⌘⇧P", style: .default, canvasSize: size))
        let changed = both.difference(from: none)
        #expect(changed.maxY >= caption.maxY + 12 + badge.size.height - 2, "\(changed)")

        // A caption that is switched off leaves the badge where it was.
        let off = render("Hello", style: CaptionStyle(enabled: false), keystroke: shown).bitmap
        #expect(off == render(nil, keystroke: shown).bitmap)
    }

    @Test("Switched off or blank, nothing is drawn")
    func disabled() {
        let none = render(nil).bitmap
        #expect(render("Hello", style: CaptionStyle(enabled: false)).bitmap == none)
        #expect(render(" \n ").bitmap == none)
    }

    @Test("Captions are reused, and only a few are kept")
    func cache() throws {
        let renderer = CaptionOverlayRenderer()
        let first = try #require(renderer.badge(text: "a", style: .default, canvasSize: size))
        let second = try #require(renderer.badge(text: "a", style: .default, canvasSize: size))
        #expect(first.image === second.image)
        for index in 0..<100 { _ = renderer.badge(text: "\(index)", style: .default, canvasSize: size) }
        #expect((1...32).contains(renderer.cachedBadgeCount))
    }
}

@Suite("RecordingProject captions")
struct RecordingProjectCaptionTests {
    private let project = RecordingProject(
        sourceVideoURL: URL(fileURLWithPath: "/tmp/video.mov"),
        videoDuration: 10,
        videoSize: CGSize(width: 1920, height: 1080),
        recordingAreaSize: CGSize(width: 960, height: 540),
        captions: [cue(1, 2, "Hello\n你好"), cue(3, 4.5, "Bye")],
        captionStyle: CaptionStyle(enabled: false, position: .top, size: .large, appearance: .outline),
        createdAt: Date(timeIntervalSinceReferenceDate: 0)
    )

    @Test("Captions and their style survive encoding")
    func roundTrip() throws {
        let data = try JSONEncoder().encode(project)
        #expect(try JSONDecoder().decode(RecordingProject.self, from: data) == project)
    }

    @Test("Older projects open without captions and with the default style")
    func legacyProject() throws {
        var json = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(project)) as? [String: Any]
        )
        json["captions"] = nil
        json["captionStyle"] = nil
        let decoded = try JSONDecoder().decode(
            RecordingProject.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(decoded.captions.isEmpty)
        #expect(decoded.captionStyle == .default)

        let partial = try JSONDecoder().decode(CaptionStyle.self, from: Data(#"{"position":"top"}"#.utf8))
        #expect(partial == CaptionStyle(position: .top))
    }
}

@Suite("Visible speech")
struct CaptionVisibilityTests {
    private func project(_ words: [String], text: String, cut: Range<Int>) -> RecordingProject {
        let duration = Double(words.count)
        return RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "sample.mov"), videoDuration: duration, videoSize: .zero,
            recordingAreaSize: .zero, trimRegions: [.init(startTime: Double(cut.lowerBound), endTime: Double(cut.upperBound))],
            transcript: Transcript(locale: "en-US", trackIDs: [0], texts: words, times: words.indices.flatMap { [Double($0), Double($0 + 1)] }),
            captions: [cue(0, duration, text)]
        )
    }

    @Test func matchingAndCorrected() {
        for text in ["one blue three", "One glue, three!", "one blue! three"] {
            var p = project(["one", "blue", "three"], text: text, cut: 1..<2)
            #expect(p.visibleCaptions.first?.text == (text == "One glue, three!" ? "One three!" : "one three"))
            #expect(p.captionVisibility.changes.values.first?.needsReview == false)
            p.trimRegions = []
            #expect(p.visibleCaptions.first?.text == text)
        }
        let p = project(["甲", "乙", "丙"], text: "甲已，丙", cut: 1..<2)
        #expect(p.visibleCaptions.first?.text == "甲丙")
        #expect(p.captionVisibility.changes.values.first?.removedCharacters == IndexSet(integersIn: 1..<3))
    }

    @Test func importedAndRewritten() {
        var p = project(["one", "two", "three", "four", "five"], text: "甲乙丙丁戊", cut: 0..<2)
        #expect(p.visibleCaptions.first?.text == "丙丁戊")
        #expect(p.captionVisibility.changes.values.first?.needsReview == true)
        p.transcript = nil
        p.captions = SubtitleFileCodec.parse("1\n00:00:00,000 --> 00:00:05,000\nshort verylong, three four five")
        #expect(p.visibleCaptions.first?.text == "three four five")
        #expect(p.captionVisibility.changes.values.first?.needsReview == true)
    }

    @Test func speedMuteAndEffectiveTimes() throws {
        var p = project(["one", "two", "three", "four"], text: "one two three four", cut: 0..<1)
        p.effectSegments = [.init(startTime: 1, endTime: 3, payload: .speed(.init(rate: 2, muteAudio: true)))]
        #expect(p.visibleCaptions.map(\.text) == ["four"])
        let word = try #require(p.visibleTranscript?.words.first)
        #expect(word.text == "four")
        #expect(word.start == 1 && word.end == 2)
        #expect(p.captions[0].text == "one two three four")
    }

    @Test func randomCutsNeverPublishDeletedWords() throws {
        let words = (0..<24).map { String(format: "w%02d", $0) }
        var p = project(words, text: words.joined(separator: " "), cut: 0..<1)
        var seed: UInt64 = 873
        for _ in 0..<100 {
            seed = seed &* 6364136223846793005 &+ 1
            let indices = words.indices.filter { (seed >> ($0 + 24)) & 1 == 1 }
            p.trimRegions = indices.map { .init(startTime: Double($0), endTime: Double($0 + 1)) }
            let expected = words.indices.filter { !indices.contains($0) }.map { words[$0] }
            let rendered = p.visibleCaptions
            let srt = SubtitleFileCodec.serialize(SubtitleFileCodec.remapForExport(rendered, speedMap: p.speedMap), format: .srt)
            #expect(rendered.map(\.text).joined() == expected.joined(separator: " "))
            #expect(SubtitleFileCodec.parse(srt).map(\.text) == rendered.map(\.text))
            #expect(p.visibleTranscript?.words.map(\.text) == expected)
        }
    }
}

extension CaptionVisibilityTests {
    private func muted(_ start: Double, _ end: Double) -> RecordingEffectSegment {
        .init(startTime: start, endTime: end, payload: .speed(.init(rate: 2, muteAudio: true)))
    }

    @Test func importedAcrossMute() {
        var p = project(Array(repeating: "speech", count: 14), text: "", cut: 0..<0)
        p.effectSegments = [muted(1, 12)]
        p.captions = SubtitleFileCodec.parse("1\n00:00:00,000 --> 00:00:13,800\nShow the entire dashboard")
        #expect(p.visibleCaptions == p.captions)
        #expect(p.captionVisibility.changes.isEmpty)
        #expect(p.visibleTranscript?.words.count == 3)
        for format in [SubtitleFormat.srt, .vtt] {
            let remapped = SubtitleFileCodec.remapForExport(p.visibleCaptions, speedMap: p.speedMap)
            let file = SubtitleFileCodec.serialize(remapped, format: format)
            expect(SubtitleFileCodec.parse(file), [(0, 8.3, "Show the entire dashboard")])
        }
    }

    @Test func rewrittenAndLegacyInsideMute() {
        var p = project(["one", "two", "three"], text: "Chapter IV", cut: 0..<0)
        p.effectSegments = [muted(0, 3)]
        #expect(p.visibleCaptions == p.captions)
        #expect(p.captionVisibility.changes.isEmpty)
        #expect(p.visibleTranscript?.words.isEmpty == true)
        p.transcript = nil
        p.captions[0].text = "one two three"
        #expect(p.visibleCaptions == p.captions)
        #expect(p.captionVisibility.changes.isEmpty)
    }

    @Test func correctedSpeechAndLaterUnmute() {
        var p = project(["one", "two", "three"], text: "one too three", cut: 0..<0)
        p.effectSegments = [muted(0, 3)]
        #expect(p.visibleCaptions.isEmpty)
        #expect(p.captionVisibility.changes.values.first?.needsReview == false)
        p.effectSegments.append(.init(startTime: 1, endTime: 2, payload: .speed(.init(rate: 2, muteAudio: false))))
        #expect(p.visibleCaptions.map(\.text) == ["too"])
        #expect(p.visibleTranscript?.words.map(\.text) == ["two"])
    }

    @Test func onlyCutsAffectUnalignedText() {
        var p = project(["one", "two", "three", "four"], text: "甲乙丙丁", cut: 0..<1)
        for hasTranscript in [true, false] {
            if !hasTranscript { p.transcript = nil }
            p.effectSegments = [muted(1, 4)]
            #expect(p.visibleCaptions.map(\.text) == ["乙丙丁"])
            #expect(p.captionVisibility.changes.values.first?.removedCharacters == IndexSet(integer: 0))
            #expect(p.captionVisibility.changes.values.first?.needsReview == true)
            p.trimRegions.append(.init(startTime: 1, endTime: 4))
            #expect(p.visibleCaptions.isEmpty)
            #expect(p.captionVisibility.changes.values.first?.needsReview == false)
            p.trimRegions.removeLast()
        }
    }
}

extension CaptionVisibilityTests {
    private func generated(_ original: String = "one two three four") -> RecordingProject {
        var p = project(["one", "two", "three", "four"], text: original, cut: 0..<0)
        p.transcript = nil
        p.effectSegments = [muted(0, 4)]
        p.captions = [.init(startTime: 0, endTime: 4, text: original, recognizedText: original)]
        return p
    }

    @Test func generatedWithoutTranscriptAndAfterReopening() throws {
        var p = generated("甲乙丙丁")
        for text in ["甲乙丙丁", "甲乙丙戊", "甲乙戊己"] {
            p.captions[0].text = text
            #expect(p.visibleCaptions.isEmpty)
            #expect(p.captionVisibility.changes.values.first?.needsReview == false)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try p.save(to: url)
        p = try RecordingProject.load(from: url)
        #expect(p.visibleCaptions.isEmpty)
        p.captions[0].text = "甲戊己庚"
        #expect(p.visibleCaptions == p.captions)
        #expect(p.captionVisibility.changes.isEmpty)
        p.trimRegions = [.init(startTime: 0, endTime: 1)]
        #expect(p.visibleCaptions.map(\.text) == ["戊己庚"])
        #expect(p.captionVisibility.changes.values.first?.needsReview == true)
    }

    @Test func recognitionIsOptionalAndStableAcrossEditsAndCopies() throws {
        struct LegacyCue: Codable {
            let id: UUID
            let startTime: Double
            let endTime: Double
            let text: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manual = cue(0, 4, "Title")
        let old = LegacyCue(id: manual.id, startTime: 0, endTime: 4, text: "Title")
        #expect(try encoder.encode(manual) == encoder.encode(old))
        var p = generated()
        p.transcript = project(["one", "two", "three", "four"], text: "", cut: 0..<0).transcript
        let corrected = try p.applyingTranscriptEdits([.setText(1, "too")]).project
        var copy = corrected.captions[0]
        copy.id = UUID()
        #expect(copy.recognizedText == "one two three four")
        #expect(copy.text == "one too three four")
        let legacy = try JSONDecoder().decode(LegacyCue.self, from: encoder.encode(copy))
        #expect(legacy.id == copy.id && legacy.text == copy.text)
        #expect(legacy.startTime == 0 && legacy.endTime == 4)
    }

    @Test func generatedFallbackUsesProportionsUnlessWordsAlign() {
        var p = generated()
        p.effectSegments = [muted(1, 3)]
        #expect(p.visibleCaptions.map(\.text) == ["one four"])
        #expect(p.captionVisibility.changes.values.first?.needsReview == true)
        p.trimRegions = [.init(startTime: 0, endTime: 1)]
        p.transcript = Transcript(locale: "en", trackIDs: [0], texts: ["unrelated"], times: [0, 4])
        #expect(p.visibleCaptions.map(\.text) == ["four"])
        #expect(p.captionVisibility.changes.values.first?.needsReview == true)
        p.trimRegions = []
        p.transcript = Transcript(locale: "en", trackIDs: [0], texts: ["one", "two", "three", "four"],
                                  times: [0, 0.5, 0.5, 1, 1, 3, 3, 4])
        #expect(p.visibleCaptions.map(\.text) == ["one two four"])
        #expect(p.captionVisibility.changes.values.first?.needsReview == false)
    }
}
