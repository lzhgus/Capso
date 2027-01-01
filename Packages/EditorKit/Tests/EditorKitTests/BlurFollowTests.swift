import AVFoundation
import CoreImage
import CoreText
import Testing
@testable import EditorKit

@Suite("Content-following blur")
struct BlurFollowTests {
    private typealias Track = BlurFollowTrack
    private let size = CGSize(width: 512, height: 512)
    private let home = CGRect(x: 128, y: 192, width: 192, height: 32)
    private var target: NormalizedRect {
        NormalizedRect(x: home.minX / 512, y: home.minY / 512, width: home.width / 512, height: home.height / 512)
    }

    private enum Scene {
        case clear, hover, occluded, similar, similarHorizontal, page, pointer(Int)
    }

    /// The oracle is the drawing rectangle, independent of the matcher's output.
    private func draw(_ box: CGRect, _ scene: Scene) throws -> CVPixelBuffer {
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
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 16, nil)
            ])
            context.textPosition = CGPoint(x: rect.minX + 3, y: 512 - rect.maxY + 10)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        if case .page = scene {
            label("Settings", at: home)
            return buffer
        }
        for i in -10...10 where i != 0 {
            if case .similar = scene, i == 2 { continue }
            label("Member \(i * 1357)", at: box.offsetBy(dx: 0, dy: CGFloat(i * 48)))
        }
        if case .hover = scene {
            context.setFillColor(gray: 0.68, alpha: 1)
            context.fill(CGRect(x: box.minX, y: 512 - box.maxY, width: box.width, height: box.height))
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
        let strip = try BlurFollowAnalyzer.Strip(size: size, target: target, axis: axis)
        let template = try strip.pixels(draw(home, .clear), referenceOnly: true)
        var matcher = BlurFollowMatcher(reference: template, width: strip.columns.count)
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
            let pixels = try strip.pixels(draw(box, scene))
            let frame = matcher.process(pixels, time: Double(i))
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
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 512, AVVideoHeightKey: 512,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false, AVVideoAverageBitRateKey: 5_000_000]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let times = [0, 1, 7, 8, 10, 11, 20]
        for (i, tick) in times.enumerated() {
            let buffer = try draw(home.offsetBy(dx: 0, dy: CGFloat(i - 3) * 30), .clear)
            while !input.isReadyForMoreMediaData {
                try #require(writer.status == .writing)
                try await Task.sleep(for: .milliseconds(1))
            }
            try #require(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(tick), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
        let track = try await BlurFollowAnalyzer.analyze(source: url, target: target, axis: .vertical,
                                                        interval: 0...0.7, referenceTime: 8.0 / 30)
        let held = try await BlurFollowAnalyzer.analyze(source: url, target: target, axis: .vertical,
                                                       interval: 0...0.7, referenceTime: 0.302)
        #expect(held == track)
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
                let result = try await BlurFollowAnalyzer.analyze(source: url, target: target, axis: .vertical,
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
}
