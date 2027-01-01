import AVFoundation
import CoreImage
import CoreText
import Testing
@testable import EditorKit

// Bound concurrent AVAssetReader sessions when several movie fixtures run together.
@Suite("Content-following blur", .serialized)
struct BlurFollowTests {
    private typealias Track = BlurFollowTrack
    private let size = CGSize(width: 512, height: 512)
    private let home = CGRect(x: 128, y: 192, width: 192, height: 32)
    private var target: NormalizedRect {
        NormalizedRect(x: home.minX / 512, y: home.minY / 512, width: home.width / 512, height: home.height / 512)
    }

    @Test func optionalBoxTimeIsCompatibleWithFixedBlurs() throws {
        struct Legacy: Codable { let rect: NormalizedRect; let radius: Double }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let decoder = JSONDecoder()
        let old = try encoder.encode(Legacy(rect: target, radius: 20))
        let fixed = try decoder.decode(BlurEffectPayload.self, from: old)
        #expect(try encoder.encode(fixed) == old)
        var object = try #require(JSONSerialization.jsonObject(with: old) as? [String: Any])
        object["boxTime"] = 0.3
        let current = try decoder.decode(BlurEffectPayload.self, from: JSONSerialization.data(withJSONObject: object))
        let bytes = try encoder.encode(current)
        let restored = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(restored["boxTime"] as? Double == 0.3)
        #expect(try encoder.encode(decoder.decode(Legacy.self, from: bytes)) == old)
        object["boxTime"] = "invalid"
        #expect(try decoder.decode(BlurEffectPayload.self, from: JSONSerialization.data(withJSONObject: object)) == fixed)
    }

    @Test func uncertainNeighboursWidenWithoutChangingASightingToUnknown() {
        let frames = (0..<8).map { tick in
            let seen = (2...5).contains(tick)
            return Track.Frame(time: Double(tick), span: seen ? 192..<224 : 0..<512,
                               state: seen ? .visible : .unknown)
        }
        let track = Track(axis: .vertical, target: target, interval: 0...8,
                          length: 512, breadth: 512, frames: frames)
        #expect(track.runs(in: 0..<8).map(\.state) == [.unknown, .lost, .visible, .lost, .unknown])
        for time in [2.0, 5.0] {
            #expect(track.rect(at: time, sampleTime: time) == track.strip)
        }
    }

    @Test func statusRunsClipToEditsAndMarkUnanalyzedExtensions() throws {
        let frames = (2...6).map { i in
            Track.Frame(time: Double(i), span: (150 + i)..<(190 + i), state: .visible)
        }
        let track = Track(axis: .vertical, target: target, interval: 2...6, length: 512,
                          breadth: 512, frames: frames, referenceTime: 3.25)
        let saved = try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(track))
        #expect(saved.referenceTime == 3.25)
        let runs = saved.runs(in: 0..<8)
        #expect(runs.map(\.state) == [.unknown, .visible, .unknown])
        #expect(runs.map(\.range) == [0..<2, 2..<6, 6..<8])
        #expect(saved.runs(in: 2.3..<3.4).map(\.range) == [2.3..<3.4])
        #expect(saved.runs(in: 6..<9).map(\.state) == [.unknown])
        #expect(saved.runs(in: 2..<2).isEmpty)
        #expect(saved.rect(at: 3, sampleTime: 4, displayTime: 7) == saved.strip)
    }

    private enum Scene {
        case clear, hover, occluded, similar, similarHorizontal, page, pointer(Int)
        case blank, fields(String), twin(rows: Int, selected: Bool)
    }

    /// The oracle is the drawing rectangle, independent of the matcher's output.
    private func draw(_ box: CGRect, _ scene: Scene, ink: Int = 0) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 512, 512, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         nil, &image)
        try #require(status == kCVReturnSuccess)
        let buffer = try #require(image)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1), 128,
               CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1))
        let context = try #require(CGContext(data: CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
            width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0.96, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        func label(_ string: String, at rect: CGRect) {
            let text = NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 16, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: CGFloat(ink) / 255, alpha: 1)
            ])
            context.textPosition = CGPoint(x: rect.minX + 3, y: 512 - rect.maxY + 10)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        if case .blank = scene { return buffer }
        if case .fields(let value) = scene {
            for dy: CGFloat in [0, 96] {
                let field = CGRect(x: box.minX, y: 512 - box.maxY - dy, width: box.width, height: box.height)
                context.setFillColor(gray: 0.59, alpha: 1)
                context.fill(field.insetBy(dx: 2, dy: 2))
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(field.insetBy(dx: 3, dy: 3))
            }
            label(value, at: box)
            return buffer
        }
        if case .page = scene {
            label("Settings", at: home)
            return buffer
        }
        for i in -10...10 where i != 0 {
            if case .twin(let rows, _) = scene, i == rows {
                label("sam@example.com", at: box.offsetBy(dx: 0, dy: CGFloat(i * 48)))
                continue
            }
            if case .similar = scene, i == 2 { continue }
            label("Member \(i * 1357)", at: box.offsetBy(dx: 0, dy: CGFloat(i * 48)))
        }
        switch scene {
        case .hover, .twin(_, true):
            context.setFillColor(gray: 0.68, alpha: 1)
            context.fill(CGRect(x: box.minX, y: 512 - box.maxY, width: box.width, height: box.height))
        default: break
        }
        label("sam@example.com", at: box)
        context.setFillColor(gray: 0.4, alpha: 1)
        switch scene {
        case .occluded, .similar, .similarHorizontal:
            context.fill(CGRect(x: box.midX, y: 512 - box.maxY, width: 100, height: 32))
            if case .similar = scene { label("san@example.com", at: box.offsetBy(dx: 0, dy: 96)) }
            if case .similarHorizontal = scene {
                label("san@example.com", at: box.offsetBy(dx: box.minX >= 192 ? -192 : 192, dy: 0))
            }
        case .pointer(let x):
            context.setFillColor(gray: 0, alpha: 1)
            context.move(to: CGPoint(x: box.minX + CGFloat(x), y: 512 - box.minY - 4))
            context.addLine(to: CGPoint(x: box.minX + CGFloat(x), y: 512 - box.maxY))
            context.addLine(to: CGPoint(x: box.minX + CGFloat(x + 16), y: 512 - box.minY - 21))
            context.fillPath()
        default: break
        }
        return buffer
    }

    @Test("Known list positions, including one-frame sampling skew", arguments: [5, 30, 120], [false, true])
    func list(speed: Int, horizontal: Bool) throws {
        let axis: Track.Axis = horizontal ? .horizontal : .vertical
        var pass = try BlurFollowAnalyzer.Pass(size: size, target: target, axis: axis)
        try pass.prepare(draw(home, .clear))
        let origin = Int(horizontal ? home.minX : home.minY)
        let length = Int(horizontal ? home.width : home.height)
        let steps = Array(stride(from: origin, through: -length - speed, by: -speed).reversed())
        let forward = Array(stride(from: origin + speed, through: 512 + speed, by: speed))
        let positions = steps + forward + forward.reversed() + [origin, origin, origin, origin] + steps.reversed()
        var sequence: [(Int, Scene)] = positions.map { ($0, .clear) }
        // Stop mid-scroll and immediately reverse direction.
        sequence += [origin, origin + speed, origin + speed, origin + speed, origin].map { ($0, .clear) }
        for scene in [Scene.occluded, horizontal ? .similarHorizontal : .similar, .hover, .page] {
            sequence += [(origin, .clear), (origin + speed, scene), (origin, scene), (origin, .clear)]
        }
        for i in 0..<12 { sequence.append((origin + (i % 2) * speed, .pointer(i * 12))) }
        sequence += [(origin, .clear), (origin, .clear), (origin, .clear)]
        var truth: [CGRect] = []
        var frames: [Track.Frame] = []
        let screen = CGRect(origin: .zero, size: size)
        for (i, entry) in sequence.enumerated() {
            let (p, scene) = entry
            let box = horizontal ? CGRect(x: p, y: 192, width: 192, height: 32)
                                 : CGRect(x: 128, y: p, width: 192, height: 32)
            let buffer = try draw(box, scene)
            try pass.process(buffer, time: Double(i))
            // Preserve the forward prediction before later samples can backfill it.
            let frame = try #require(pass.frames.last)
            frames.append(frame)
            truth.append(CGRect(x: box.minX, y: 512 - box.maxY, width: box.width, height: box.height).intersection(screen))
            switch scene {
            case .clear where screen.contains(box): #expect(frame.state == .visible)
            case .page: #expect(frame.state == .unknown)
            case .occluded, .similar, .similarHorizontal, .hover, .pointer: #expect(frame.state != .visible)
            default: break
            }
        }
        let track = Track(axis: axis, target: target, interval: 0...Double(sequence.count),
                          length: 512, breadth: 512, frames: frames)
        let backfilled = Track(axis: axis, target: target, interval: 0...Double(sequence.count),
                               length: 512, breadth: 512, frames: pass.frames)
        let stored = try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(track))
        #expect(stored == track)
        let legacy = try legacyRect(track)
        let area = home.width * home.height
        let effect = RecordingEffectSegment(startTime: 0, endTime: stored.end, payload: .blur(.init(follow: stored)))
        let compositor = FrameCompositor(sourceSize: size, backgroundStyle: BackgroundStyle(enabled: false), outputScale: 1)
        let ci = CIContext()
        let gray = CGColorSpaceCreateDeviceGray()
        // A sharp stripe at every pixel makes a single omitted edge detectable,
        // including the blank margin around the text.
        let stripes = CIImage(bitmapData: Data(repeating: 0xFF, count: 512), bytesPerRow: 512,
                              size: CGSize(width: 512, height: 1), format: .L8, colorSpace: gray)
            .composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 512, height: 2)))
            .applyingFilter("CIAffineTile").cropped(to: screen)
        for i in frames.indices {
            let time = Double(i)
            let rect = stored.rect(at: time, sampleTime: time).cgRect(in: size).integral
            let raw = stored.rect(frames[i].span).cgRect(in: size).integral
            let before = max(0, i - 1), after = min(frames.count - 1, i + 1)
            let expected = truth[before].union(truth[i]).union(truth[after])
            if !expected.isNull {
                #expect(rect.contains(expected), "At frame \(i), including adjacent pixels")
                let recovered = backfilled.rect(at: time, sampleTime: time).cgRect(in: size).integral
                #expect(recovered.contains(expected), "After backfill at frame \(i)")
                try autoreleasepool {
                    let image = compositor.compose(frame: stripes, zoomTransform: .identity, cursorPosition: nil,
                                                   cursorImage: nil, blurEffects: [effect], time: time)
                    let width = Int(expected.width)
                    var bytes = [UInt8](repeating: 0, count: width * Int(expected.height))
                    ci.render(image, toBitmap: &bytes, rowBytes: width, bounds: expected, format: .L8, colorSpace: gray)
                    try #require(!bytes.contains(255) && !bytes.contains(0), "Sharp pixels at frame \(i)")
                }
            }
            #expect(legacy.contains(rect))
            #expect(rect.width >= home.width && rect.height >= home.height)
            let held = Double(max(0, i - 7))
            let preview = stored.rect(at: time, sampleTime: time, displayTime: held).cgRect(in: size).integral
            #expect(preview.contains(rect))
            #expect(preview.contains(stored.rect(at: held, sampleTime: held).cgRect(in: size).integral))
            if frames[i].state == .visible {
                #expect(raw.width * raw.height <= 1.5 * area)
            }
            if stored.state(at: time) == .visible {
                #expect(rect.width * rect.height <= expected.width * expected.height + 0.5 * area)
            }
        }
    }

    private func legacyRect(_ track: Track, extended: Bool = false) throws -> CGRect {
        struct Legacy: Decodable {
            struct Effect: Decodable {
                struct Blur: Decodable { var rect: NormalizedRect; var radius: Double }
                var payload: Blur
            }
            var payload: Effect
        }
        let segment = RecordingEffectSegment(startTime: track.start, endTime: track.end + (extended ? 1 : 0),
                                             payload: .blur(.init(follow: track)))
        let data = try JSONEncoder().encode(segment)
        let old = try JSONDecoder().decode(Legacy.self, from: data)
        return old.payload.payload.rect.cgRect(in: size).integral
    }

    @Test("Only moving local rows determine cumulative reach, including reversals")
    func motion() throws {
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: .vertical)
        var matcher = BlurFollowMatcher(reference: try strip.pixels(draw(home, .clear), referenceOnly: true),
                                        width: strip.columns.count)
        var last = 0
        for (i, shift) in [0, 5, 0, -5].enumerated() {
            let box = home.offsetBy(dx: 0, dy: CGFloat(shift))
            let frame = matcher.process(try strip.pixels(draw(box, i == 0 ? .clear : .hover)), time: Double(i))
            #expect(frame.state == (i == 0 ? .visible : .lost))
            #expect(frame.span.count >= last + 10)
            #expect(frame.span.count < 512)
            last = frame.span.count
        }
    }

    @Test("Extended time is fully protected, even after a legacy round trip")
    func extensionAndCoding() throws {
        let frames = [Track.Frame(time: 1, span: 190..<226, state: .visible),
                      Track.Frame(time: 2, span: 220..<256, state: .visible)]
        let track = Track(axis: .vertical, target: target, interval: 1...3, length: 512, breadth: 512, frames: frames)
        #expect(track.rect(at: 0.9, sampleTime: 1) == track.strip)
        #expect(track.rect(at: 3.1, sampleTime: 3.1) == track.strip)
        #expect(try legacyRect(track).height == 66)
        #expect(try legacyRect(track, extended: true).height == 512)
        var payload = BlurEffectPayload(follow: track)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(payload)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["follow"] = ["records": "bad"]
        let damaged = try JSONDecoder().decode(BlurEffectPayload.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(damaged.follow == nil)
        #expect(damaged.rect == track.envelope)
        payload.rect = target
        #expect(payload.follow == nil)
        struct Fixed: Encodable { let rect: NormalizedRect; let radius: Double }
        #expect(try encoder.encode(payload) == encoder.encode(Fixed(rect: target, radius: 18)))
    }

    @Test("A held frame uses the union of clock, cut and displayed source samples")
    func composedPixels() throws {
        let frames = (0..<9).map { i -> Track.Frame in
            let y = 40 + i * 48
            return .init(time: Double(i), span: y..<(y + 36), state: .visible)
        }
        let track = Track(axis: .vertical, target: target, interval: 0...9, length: 512, breadth: 512, frames: frames)
        let effect = RecordingEffectSegment(startTime: 0, endTime: 9, payload: .blur(.init(follow: track)))
        #expect([effect].blurChanges(from: 1, to: 2))
        #expect(![effect].blurChanges(from: 1.1, to: 1.9))
        let compositor = FrameCompositor(sourceSize: size, backgroundStyle: BackgroundStyle(enabled: false), outputScale: 1)
        let ci = CIContext()
        let source = CIImage(color: .white).cropped(to: CGRect(x: 200, y: 0, width: 2, height: 512))
            .composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
        func column(_ displayed: Double?) -> [UInt8] {
            let image = compositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil,
                                           blurEffects: [effect], time: 1, sampleTime: 3, displayTime: displayed)
            var bytes = [UInt8](repeating: 0, count: 512 * 4)
            ci.render(image, toBitmap: &bytes, rowBytes: 4, bounds: CGRect(x: 200, y: 0, width: 1, height: 512),
                      format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return (0..<512).map { bytes[$0 * 4] }
        }
        let exported = column(nil)
        let preview = column(7)
        #expect(exported[40..<268].allSatisfy { $0 < 128 })
        #expect(exported[268...].allSatisfy { $0 == 255 })
        #expect(preview[40..<460].allSatisfy { $0 < 128 })
        #expect(preview[460...].allSatisfy { $0 == 255 })
    }

    @Test("Stream source samples, reference a middle frame and discard cancelled work")
    func video() async throws {
        let times = [0, 1, 7, 8, 10, 11, 20]
        let url = try await movie(times: times) { i in
            try draw(home.offsetBy(dx: 0, dy: CGFloat(i - 3) * 30), .clear)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let track = try await BlurFollowAnalyzer.analyze(source: url, target: target,
                                                        interval: 0...0.7, referenceTime: 8.0 / 30)
        let held = try await BlurFollowAnalyzer.analyze(source: url, target: target,
                                                       interval: 0...0.7, referenceTime: 0.302)
        #expect(held == track)
        #expect(held.referenceTime == 8.0 / 30)
        for (i, tick) in times.enumerated() {
            let t = Double(tick) / 30
            let box = home.offsetBy(dx: 0, dy: CGFloat(i - 3) * 30)
            let actual = track.rect(at: t, sampleTime: t).cgRect(in: size)
            #expect(track.state(at: t) == .visible)
            if i > 0 && i < times.count - 1 { #expect(actual.midY == 512 - box.midY) }
            #expect(actual.contains(CGRect(x: box.minX, y: 512 - box.maxY, width: box.width, height: box.height)))
        }
        let original = BlurEffectPayload(rect: target)
        let worker = Task {
            var payload = original
            do {
                let result = try await BlurFollowAnalyzer.analyze(source: url, target: target,
                                                                  interval: 0...0.7, referenceTime: 8.0 / 30) { progress in
                    if progress > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                }
                payload = BlurEffectPayload(follow: result)
            } catch is CancellationError {}
            return payload
        }
        #expect(try await worker.value == original)
    }

    @Test("An obscured number must not jump to a similar row")
    func occludedNumber() {
        // Low-contrast digits pass the independent peak and mean error checks.
        // Only the left stroke remains visible when another row scrolls into view.
        let width = 64, height = 24, top = 48
        func number(_ last: [String]) -> [UInt8] {
            var pixels = [UInt8](repeating: 235, count: width * height)
            let one = ["00100", "01100", "00100", "00100", "00100", "00100", "01110"]
            for (offset, digits) in [(14, one), (34, last)] {
                for (y, row) in digits.enumerated() {
                    for (x, bit) in row.enumerated() where bit == "1" {
                        for dy in 0..<2 {
                            for dx in 0..<2 {
                                pixels[(5 + y * 2 + dy) * width + offset + x * 2 + dx] = 193
                            }
                        }
                    }
                }
            }
            return pixels
        }
        // The partially covered 12 and the intact 17 are 40 pixels apart.
        let target = number(["01110", "10001", "00001", "00010", "00100", "01000", "11111"])
        let nearby = number(["11111", "00001", "00010", "00100", "00100", "00100", "00100"])
        var matcher = BlurFollowMatcher(reference: target, width: width)
        var frames: [Track.Frame] = []
        for i in 0..<7 {
            var strip = [UInt8](repeating: 235, count: width * 160)
            let obscured = (1...5).contains(i)
            let y = top - 2 * i
            for row in 0..<height {
                for x in 0..<width {
                    let index = row * width + x
                    if !obscured || x < 19 { strip[(y + row) * width + x] = target[index] }
                    if obscured { strip[(y + row + 40) * width + x] = nearby[index] }
                }
            }
            frames.append(matcher.process(strip, time: Double(i)))
        }
        let track = Track(axis: .vertical, target: .init(x: 0, y: 0.3, width: 1, height: 0.15),
                          interval: 0...7, length: 160, breadth: width, frames: frames)
        for i in frames.indices {
            let y = top - 2 * i
            let mask = track.rect(at: Double(i), sampleTime: Double(i))
                .cgRect(in: CGSize(width: width, height: 160)).integral
            let exposed = CGRect(x: 0, y: 160 - y - height, width: (1...5).contains(i) ? 19 : width, height: height)
            #expect(mask.contains(exposed), "Frame \(i), mask \(mask), visible \(exposed)")
        }
        #expect(frames.first?.state == .visible)
        #expect(frames.last?.state == .visible)
    }

    private func movie(times: [Int], frame: (Int) throws -> CVPixelBuffer) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 512, AVVideoHeightKey: 512,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false, AVVideoAverageBitRateKey: 5_000_000]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for (i, tick) in times.enumerated() {
            let buffer = try frame(i)
            while !input.isReadyForMoreMediaData {
                try #require(writer.status == .writing)
                try await Task.sleep(for: .milliseconds(1))
            }
            try #require(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(tick), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
        return url
    }

    private func checkRows(_ scenes: [Scene], step: Int = 0, ink: Int = 0) throws {
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: .vertical)
        let reference = try strip.pixels(draw(home, scenes[0], ink: ink), referenceOnly: true)
        var matcher = BlurFollowMatcher(reference: reference, width: strip.columns.count)
        var frames: [Track.Frame] = []
        for (i, scene) in scenes.enumerated() {
            let box = home.offsetBy(dx: 0, dy: CGFloat(-i * step))
            frames.append(matcher.process(try strip.pixels(draw(box, scene, ink: ink)), time: Double(i)))
        }
        let track = Track(axis: .vertical, target: target, interval: 0...Double(scenes.count),
                          length: 512, breadth: 512, frames: frames)
        for (i, frame) in frames.enumerated() {
            let y = 192 - i * step
            let actual = track.rect(at: frame.time, sampleTime: frame.time).cgRect(in: size).integral
            #expect(frame.state != .visible || frame.span.contains(y + 16), "Wrong row at \(i): \(frame.span)")
            #expect(actual.contains(CGRect(x: 128, y: 512 - y - 32, width: 96, height: 32)), "Leak at \(i)")
        }
    }

    @Test func typingIntoFirstField() throws {
        try checkRows(["", "", "s", "sam@ex", "sam@example.com"].map(Scene.fields))
    }

    @Test func hoverFirstCopy() throws {
        let both = Scene.twin(rows: 2, selected: false)
        let hover = Scene.twin(rows: 2, selected: true)
        try checkRows([both, both, hover, hover, both])
    }

    @Test func copyAppearsOnSelection() throws {
        let selected = Scene.twin(rows: 2, selected: true)
        try checkRows([.clear, .clear, selected, selected])
    }

    @Test func copyScrollsIntoView() throws {
        try checkRows([.clear] + Array(repeating: .twin(rows: 9, selected: true), count: 21), step: 8)
    }

    @Test(arguments: [45, 55]) func faintNeighbour(contrast: Int) throws {
        try checkRows([.clear, .clear, .similar, .similar, .clear], ink: 245 - contrast)
    }

    @Test func blankTemplate() async throws {
        let url = try await movie(times: [0, 1, 2]) { _ in try draw(home, .blank) }
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: BlurFollowAnalyzer.Failure.noTrackableContent) {
            try await BlurFollowAnalyzer.analyze(source: url, target: target,
                                                 interval: 0...0.1, referenceTime: 0)
        }
    }

    @Test("Repeated content rejects the whole movie, including copies appearing after selection",
          arguments: [0, 1, 2, 3])
    func duplicateMovie(_ scenario: Int) async throws {
        let count = scenario == 3 ? 22 : 5
        let url = try await movie(times: Array(0..<count)) { i in
            switch scenario {
            case 0: return try draw(home, .fields(i < 2 ? "" : "sam@example.com"))
            case 1: return try draw(home, .twin(rows: 2, selected: i >= 2))
            case 2: return try draw(home, i < 2 ? .clear : .twin(rows: 2, selected: true))
            default:
                return try draw(home.offsetBy(dx: 0, dy: CGFloat(-8 * i)), i == 0 ? .clear : .twin(rows: 9, selected: true))
            }
        }
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: BlurFollowAnalyzer.Failure.nonUniqueContent) {
            try await BlurFollowAnalyzer.analyze(source: url, target: target, interval: 0...Double(count) / 30, referenceTime: 0)
        }
    }

    @Test("Direction follows the most source matches, with vertical winning a tie",
          arguments: [CGPoint.zero, CGPoint(x: 12, y: 0), CGPoint(x: 0, y: 12)])
    func direction(step: CGPoint) async throws {
        let url = try await movie(times: Array(0..<7)) { i in
            try draw(home.offsetBy(dx: CGFloat(i) * step.x, dy: CGFloat(i) * step.y), .clear)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let track = try await BlurFollowAnalyzer.analyze(source: url, target: target, interval: 0...0.2, referenceTime: 0)
        #expect(track.axis == (step.x == 0 ? .vertical : .horizontal))
        for i in 0..<7 {
            let time = Double(i) / 30
            let box = home.offsetBy(dx: CGFloat(i) * step.x, dy: CGFloat(i) * step.y)
            let expected = CGRect(x: box.minX, y: 512 - box.maxY, width: box.width, height: box.height)
            #expect(track.rect(at: time, sampleTime: time).cgRect(in: size).contains(expected))
        }
    }

    @Test("Pointer over a row scrolling by 38 pixels per frame")
    func pointerInMotion() throws {
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: .vertical)
        let template = try strip.pixels(draw(home, .clear), referenceOnly: true)
        var matcher = BlurFollowMatcher(reference: template, width: strip.columns.count)
        var frames: [Track.Frame] = []
        for i in 0..<6 {
            let box = home.offsetBy(dx: 0, dy: CGFloat(38 * i))
            let scene: Scene = (1...4).contains(i) ? .pointer(30 + i * 12) : .clear
            frames.append(matcher.process(try strip.pixels(draw(box, scene)), time: Double(i)))
        }
        let track = Track(axis: .vertical, target: target, interval: 0...6, length: 512, breadth: 512, frames: frames)
        #expect(!matcher.ambiguous)
        for i in frames.indices {
            let rect = track.rect(at: Double(i), sampleTime: Double(i)).cgRect(in: size).integral
            #expect(rect.height < 200, "Frame \(i), \(rect)")
            #expect(rect.contains(CGRect(x: 128, y: 512 - 224 - i * 38, width: 192, height: 32)))
        }
    }

    @Test("An inexact row between high peaks does not split a single copy")
    func highScoreBridge() {
        // The shifted template loses the strongest contrast pair in every
        // block, yet almost all pixels agree. Peaks at rows 0 and 2 connect.
        var row = [UInt8](repeating: 48, count: 512)
        for i in 256..<512 { row[i] = 208 }
        var accented = row
        accented[0] = 0
        accented[1] = 255
        let pair = accented + row
        let reference = Array(Array(repeating: pair, count: 40).joined())
        var matcher = BlurFollowMatcher(reference: reference, width: row.count)
        let frame = matcher.process(reference + pair, time: 0)
        #expect(frame.state == .visible)
        #expect(!matcher.ambiguous)
    }

    @Test("A distant copy survives an arbitrarily small nonzero contrast after inversion")
    func lowContrastCopy() {
        let reference: [UInt8] = (0..<8192).map { i in
            ((i * 71 + i / 3) % 157 < 70) ? 0 : 255
        }
        let faint: [UInt8] = reference.map { $0 == 0 ? 129 : 128 }
        let gap = [UInt8](repeating: 180, count: reference.count)
        var matcher = BlurFollowMatcher(reference: reference, width: 256)
        _ = matcher.process(reference + gap + faint, time: 0)
        #expect(matcher.duplicateRows?.0 == 0)
        #expect(matcher.duplicateRows?.1 == 64)
    }

    @Test("An inverted copy counts even if all of its brightness probes differ")
    func invertedCopy() throws {
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: .vertical)
        var pixels = try strip.pixels(draw(home, .clear))
        let width = strip.columns.count
        let reference = Array(pixels[(192 * width)..<(224 * width)])
        var matcher = BlurFollowMatcher(reference: reference, width: width)
        pixels.replaceSubrange((288 * width)..<(320 * width), with: reference.map { 255 - $0 })
        let frame = matcher.process(pixels, time: 0)
        #expect(matcher.ambiguous)
        #expect(frame.state == .unknown)
    }

    @Test("A copy outside the last estimated range cannot resume a lost track")
    func reacquisition() throws {
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: .vertical)
        let reference = try strip.pixels(draw(home, .clear), referenceOnly: true)
        var matcher = BlurFollowMatcher(reference: reference, width: strip.columns.count)
        _ = matcher.process(try strip.pixels(draw(home, .clear)), time: 0)
        let estimate = matcher.process(try strip.pixels(draw(home.offsetBy(dx: 0, dy: 5), .hover)), time: 1)
        try #require(estimate.state == .lost)
        let other = matcher.process(try strip.pixels(draw(home.offsetBy(dx: 0, dy: 96), .clear)), time: 2)
        #expect(other.span == 0..<512)
        #expect(matcher.ambiguous)
    }

    @Test("Dissent widens a strong majority; a split vote cannot justify a narrow mask")
    func mixedVotes() throws {
        // Distinct texture per row, with a stationary background. The target
        // disappears while 16 nearby rows move in one or two directions.
        let width = 64
        var before = [UInt8](repeating: 240, count: width * 256)
        for y in 0..<16 {
            for x in 0..<width {
                before[(100 + y) * width + x] = UInt8((x * (y + 1) * 13) % 230)
            }
        }
        let ref = Array(before[100 * width..<116 * width])
        func measure(_ minority: Int, outside: Bool = true) -> Track.Frame {
            var before = before
            let origin = outside ? 60 : 100
            if outside {
                for i in ref.indices {
                    before[origin * width + i] = UInt8((i % width * (i / width + 17) * 11) % 241)
                }
            }
            var matcher = BlurFollowMatcher(reference: ref, width: width)
            let first = matcher.process(before, time: 0)
            #expect(first.state == .visible)
            var after = [UInt8](repeating: 240, count: before.count)
            for y in 0..<16 {
                let dest = origin + y + (y < minority ? -20 : 20)
                let row = before[(origin + y) * width..<(origin + y + 1) * width]
                after.replaceSubrange((dest * width)..<((dest + 1) * width), with: row)
            }
            return matcher.process(after, time: 1)
        }
        #expect(measure(2, outside: false).state == .unknown)
        let majority = measure(2)
        #expect(majority.state == .lost)
        #expect(majority.span.contains(80..<136))
        #expect(measure(8).state == .unknown)
    }

    @Test("A single track cannot cover movement in both directions")
    func mixedDirections() async throws {
        let url = try await movie(times: [0, 1, 2, 3]) { i in
            let box = i < 2 ? home.offsetBy(dx: CGFloat(i * 20), dy: 0) : home.offsetBy(dx: 0, dy: 30)
            return try draw(box, .clear)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: BlurFollowAnalyzer.Failure.mixedDirections) {
            try await BlurFollowAnalyzer.analyze(source: url, target: target, interval: 0...0.1, referenceTime: 0)
        }
    }
}

extension BlurFollowTests {
    @Test("A pinned row must stay covered while the list below it scrolls",
          arguments: [10, 12, 16, 20, 24, 30, 36, 40, 48], [-1, 1])
    func pinned(speed: Int, direction: Int) throws {
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: .vertical)
        let width = strip.columns.count
        let reference = try strip.pixels(draw(home, .clear), referenceOnly: true)
        let labels = try (6...66).map { try textRows("Entry \($0 * 7919 % 10007)", width: width, height: 24) }
        for gap in [4, 20] {
            for scene in [Scene.hover, .pointer(50), .occluded] {
                var matcher = BlurFollowMatcher(reference: reference, width: width)
                let covered = try strip.pixels(draw(home, scene), referenceOnly: true)
                var frames: [Track.Frame] = []
                for i in 0..<12 {
                    var pixels = [UInt8](repeating: 245, count: width * 512)
                    pixels.replaceSubrange(192 * width..<224 * width, with: i == 0 ? reference : covered)
                    for (index, label) in labels.enumerated() {
                        let y = 232 + (index - 24) * 24 + direction * speed * i
                        guard y >= 224 + gap, y < 512 else { continue }
                        let n = min(512 - y, 24) * width
                        pixels.replaceSubrange(y * width..<(y * width + n), with: label.prefix(n))
                    }
                    frames.append(matcher.process(pixels, time: Double(i)))
                }
                let track = Track(axis: .vertical, target: target, interval: 0...12, length: 512, breadth: 512, frames: frames)
                let raw = frames.filter { !$0.span.contains(192..<224) }.count
                let leaks = frames.filter {
                    !track.rect(at: $0.time, sampleTime: $0.time).cgRect(in: size).contains(
                        CGRect(x: 128, y: 288, width: 192, height: 32))
                }.count
                #expect(!matcher.ambiguous && raw == 0 && leaks == 0, "gap \(gap) \(scene) raw=\(raw) leaks=\(leaks)")
            }
        }
    }

    private func textRows(_ value: String, font: String = "Menlo", points: Int = 16,
                          width: Int = 216, height: Int = 32) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 245, count: width * height)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            let text = NSAttributedString(string: value, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(font as CFString, CGFloat(points), nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ])
            context.textPosition = CGPoint(x: 3, y: (height - points) / 2 + 3)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        return pixels
    }

    private static let groups: [[String]] = [
        (16...23).map { "2026-11-\($0)" },
        (121...128).map { "INV-000\($0)" },
        [10, 11, 12, 20, 21, 100, 101, 254].map { "192.168.1.\($0)" },
        ["168,300", "132,760", "85,180", "168,800", "132,700", "95,180", "160,300", "386,240"].map { "¥" + $0 },
        ["09:00", "09:30", "10:00", "10:30", "11:00", "13:30", "14:00", "18:30"],
        [4242, 4243, 1881, 4248, 5, 9424, 4142, 7242].map { String(format: "•••• %04d", $0) },
        ["138-0013-8000", "138-0013-8001", "139-0213-8470", "186-5521-0934",
         "138-0013-9000", "150-7788-1234", "138-0023-8000", "177-3090-5566"],
        ["yao.zhou", "xia.lin", "lan.yu", "tian.t", "chen.c", "su.chen", "lin.lu", "ye.zhen"].map { $0 + "@example.com" },
        ["张林", "张琳", "林晓", "李明", "王明", "李晓", "陈青", "陈清"]
    ]

    @Test("Similar rows are usable even while scrolling under a partial cover",
          arguments: 0..<9, ["Menlo", "Helvetica"])
    func similarRows(group: Int, font: String) throws {
        if group == 8 && font == "Menlo" { return }
        let width = 216
        let rows = try Self.groups[group].map {
            try textRows($0, font: group == 8 ? "PingFangSC-Regular" : font, points: font == "Menlo" ? 16 : 15)
        }
        var rejected = [Int]()
        for target in rows.indices {
            var matcher = BlurFollowMatcher(reference: rows[target], width: width)
            for i in 0..<6 {
                var pixels = [UInt8](repeating: 245, count: width * 512)
                let top = 72 - i * 6
                let y = top + target * 48
                for j in rows.indices {
                    let start = (top + j * 48) * width
                    pixels.replaceSubrange(start..<(start + rows[j].count), with: rows[j])
                }
                let obscured = (2...3).contains(i)
                if obscured {
                    for r in y..<(y + 32) {
                        let start = r * width
                        pixels.replaceSubrange(start..<(start + 48), with: repeatElement(110, count: 48))
                    }
                }
                let frame = matcher.process(pixels, time: Double(i))
                if matcher.ambiguous { rejected.append(target); break }
                #expect(frame.span.contains(y..<(y + 32)))
                #expect(matcher.matchedRow == (obscured ? nil : y))
            }
        }
        #expect(rejected.isEmpty, "Group \(group) \(font) rejected \(rejected.count)/8")
    }

    @Test func largeHeading() throws {
        let reference = try textRows("Q4 Plan", font: "Helvetica-Bold", points: 88, width: 436, height: 106)
        var matcher = BlurFollowMatcher(reference: reference, width: 436)
        for y in [120, 144] {
            var pixels = [UInt8](repeating: 245, count: 436 * 512)
            pixels.replaceSubrange(y * 436..<(y + 106) * 436, with: reference)
            let frame = matcher.process(pixels, time: Double(y))
            #expect(!matcher.ambiguous && frame.state == .visible && matcher.matchedRow == y)
        }
    }

    @Test("A pointer moves over a highlighted row without scrolling", arguments: [false, true])
    func stationarySelection(inverted: Bool) throws {
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: .vertical)
        let width = strip.columns.count
        let reference = try strip.pixels(draw(home, .clear), referenceOnly: true)
        var matcher = BlurFollowMatcher(reference: reference, width: width)
        _ = matcher.process(try strip.pixels(draw(home, .clear)), time: 0)
        for i in 1...10 {
            var pixels = try strip.pixels(draw(home, .pointer(i * 12)))
            for j in 192 * width..<224 * width {
                pixels[j] = inverted ? 255 - pixels[j] : UInt8(Int(pixels[j]) * 7 / 10)
            }
            let frame = matcher.process(pixels, time: Double(i))
            #expect(frame.span.contains(192..<224) && frame.span.count < 200)
        }
    }

    @Test("Recover partially covered incoming rows, stopping at a page change")
    func incoming() async throws {
        let url = try await movie(times: Array(0..<10)) { i in
            let box = home.offsetBy(dx: 0, dy: CGFloat(6 - i) * 6)
            return try draw(box, i < 2 ? .page : i < 6 ? .occluded : .clear)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let track = try await BlurFollowAnalyzer.analyze(source: url, target: target, interval: 0...0.3, referenceTime: 0.2)
        #expect(track.referenceTime == 0.2)
        #expect(track.state(at: 0) == .unknown)
        for i in 3...6 {
            let t = Double(i) / 30
            let rect = track.rect(at: t, sampleTime: t).cgRect(in: size)
            #expect(rect.contains(CGRect(x: 128, y: 288 - (6 - i) * 6, width: 192, height: 32)))
            #expect(rect.height <= 200)
        }
    }
}

extension BlurFollowTests {
    @Test("The editor receives the duplicate's source time and location", arguments: [-2, 2])
    func duplicateLocation(rows: Int) async throws {
        let url = try await movie(times: [0, 1, 2, 3]) { i in
            try draw(home, i < 2 ? .clear : .twin(rows: rows, selected: true))
        }
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try await BlurFollowAnalyzer.analyzeForEditing(
                source: url, target: target, interval: 0...0.1, referenceTime: 0
            )
            Issue.record("Expected a duplicate")
        } catch let duplicate as BlurFollowAnalyzer.Duplicate {
            #expect(abs(duplicate.time - 2.0 / 30) < 0.0001)
            #expect(duplicate.rect.x == target.x)
            #expect(duplicate.rect.y == target.y + Double(rows * 48) / 512)
            #expect(duplicate.rect.width == target.width && duplicate.rect.height == target.height)
        }
    }
}

extension BlurFollowTests {
    @Test func stationaryNames() throws {
        try checkStaticList(["Chen Wei", "Chen Wen", "Li Ming", "Li Min", "Wang Fang", "Wang Feng", "Lin Chen", "Lin Chun"])
    }

    @Test func stationaryAmounts() throws {
        try checkStaticList(["¥168,300", "¥168,800", "¥132,760", "¥132,700", "¥85,180", "¥95,180", "¥102,870", "¥102,670"])
    }

    private func checkStaticList(_ labels: [String]) throws {
        // Centre the text across the edge of the obscuring window so that
        // the right half of the label is still readable.
        let width = 224
        for (font, points) in [("Helvetica", 15), ("Menlo", 16), ("HelveticaNeue", 17)] {
            var list = [UInt8](repeating: 245, count: width * 640)
            for (i, text) in labels.enumerated() {
                let rows = try textRows(text, font: font, points: points, width: 124)
                for r in 0..<32 {
                    let start = (120 + i * 46 + r) * width + 80
                    list.replaceSubrange(start..<(start + 124), with: rows[r * 124..<(r + 1) * 124])
                }
            }
            for i in labels.indices {
                let y = 120 + i * 46
                let reference = Array(list[y * width..<(y + 32) * width])
                var matcher = BlurFollowMatcher(reference: reference, width: width)
                var covered = list
                for r in (y - 3)..<(y + 35) {
                    let start = r * width
                    covered.replaceSubrange(start..<(start + width / 2), with: repeatElement(112, count: width / 2))
                }
                let frames = (0..<8).map { matcher.process($0 < 2 ? list : covered, time: Double($0)) }
                #expect(!matcher.ambiguous)
                let track = Track(axis: .vertical, target: target, interval: 0...8, length: 640, breadth: 512, frames: frames)
                let misses = frames.filter {
                    let rect = track.rect(at: $0.time, sampleTime: $0.time)
                    return rect.y * 640 > Double(y) || (rect.y + rect.height) * 640 < Double(y + 32)
                }
                #expect(misses.isEmpty, "\(font) \(labels[i]) missed \(misses.count)")
            }
        }
    }

    @Test("In-place highlight and pointer may extend past the target", arguments: [0, 2, 7, 14])
    func extendedHover(extra: Int) throws {
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: .vertical)
        let width = strip.columns.count
        let reference = try strip.pixels(draw(home, .clear), referenceOnly: true)
        var matcher = BlurFollowMatcher(reference: reference, width: width)
        _ = matcher.process(try strip.pixels(draw(home, .clear)), time: 0)
        for i in 1...4 {
            let pointer = extra == 14
            var pixels = try strip.pixels(draw(home, pointer ? .pointer(50) : .hover))
            for row in (192 - extra)..<(224 + extra) where !(192..<224).contains(row) {
                if pointer {
                    if row >= 224 {
                        for x in 51..<56 { pixels[row * width + x] = 0 }
                    }
                } else {
                    for x in 0..<width { pixels[row * width + x] = 173 }
                }
            }
            let frame = matcher.process(pixels, time: Double(i))
            #expect(frame.span.contains(192..<224) && frame.span.count == 56)
        }
    }
}
