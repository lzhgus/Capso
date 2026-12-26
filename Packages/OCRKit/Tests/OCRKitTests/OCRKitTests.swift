import CoreText
import XCTest
@testable import OCRKit

final class OCRKitTests: XCTestCase {
    func testPrewarmRecognizesChineseAndEnglish() async {
        let success = await TextRecognizer.prewarm()
        XCTAssertTrue(success)
    }

    func testPrewarmRecognizesBothScriptsWithoutLanguageCorrection() async {
        let success = await TextRecognizer.prewarm(usesLanguageCorrection: false)
        XCTAssertTrue(success)
    }

    // MARK: - Large images

    func testReadsSmallTextInLargeImages() async throws {
        for (size, column, rows) in [
            (CGSize(width: 3456, height: 2234), 40, 20),
            (CGSize(width: 3456, height: 2234), 900, 20),
            (CGSize(width: 1600, height: 6000), 40, 140),
        ] {
            let image = try makeTextImage(size: size, column: column, rows: rows)
            let regions = try await TextRecognizer.recognize(image: image, languages: ["en-US"])
            XCTAssertEqual(
                regions.map(\.text),
                (0..<rows).map { "Please confirm order \(1000 + $0) today" },
                "\(size) \(column)"
            )
            for (row, region) in regions.enumerated() {
                let baseline = CGFloat(60 + row * 41)
                XCTAssertEqual(region.boundingBox.minX, CGFloat(column), accuracy: 8)
                XCTAssertTrue(region.boundingBox.minY < baseline && region.boundingBox.maxY > baseline - 10)
            }
        }
    }

    func testFindsTheSameSensitiveDataInLargeAndSmallImages() async throws {
        var found: [[String]] = []
        for size in [CGSize(width: 1000, height: 900), CGSize(width: 3456, height: 2234)] {
            let image = try makeTextImage(size: size, column: 40, rows: 20) { "Contact user\($0)@example.com today" }
            let regions = try await SensitiveDataDetector.detectRegions(in: image, languages: ["en-US"])
            found.append(regions.map(\.matchedText).sorted())
        }
        XCTAssertGreaterThan(found[0].count, 15)
        XCTAssertEqual(found[0], found[1])
    }

    func testFindsCardNumbersWhereverTilesMeet() async throws {
        let image = try makeTextImage(
            size: CGSize(width: 3456, height: 2234), column: 1000, columnStep: 17, rows: 50
        ) { _ in "4111 1111 1111 1111" }
        let regions = try await SensitiveDataDetector.detectRegions(in: image, languages: ["en-US"])
        XCTAssertEqual(regions.map(\.matchedText), Array(repeating: "4111 1111 1111 1111", count: 50))
    }

    func testReadsSlantedTextWhereTilesMeet() async throws {
        for column in [700, 1500] {
            let image = try makeTextImage(
                size: CGSize(width: 3456, height: 2234), column: column, top: 900, rows: 8, degrees: 15
            )
            let regions = try await TextRecognizer.recognize(image: image, languages: ["en-US"])
            XCTAssertEqual(
                regions.map(\.text).sorted(), (0..<8).map { "Please confirm order \(1000 + $0) today" }, "\(column)"
            )
        }
    }

    private func makeTextImage(
        size: CGSize, column: Int, columnStep: Int = 0, top: Int = 60, rows: Int, degrees: CGFloat = 0,
        text: (Int) -> String = { "Please confirm order \($0) today" }
    ) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        context.translateBy(x: CGFloat(column), y: size.height - CGFloat(top))
        context.rotate(by: degrees * .pi / 180)
        for row in 0..<rows {
            context.textPosition = CGPoint(x: row * columnStep, y: -row * 41)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(
                string: text(1000 + row), attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )), context)
        }
        return try XCTUnwrap(context.makeImage())
    }

    // MARK: - Neural engine fallback

    private static let accurateEngineError = NSError(
        domain: "TextRecognition.CRImageReaderError",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "The operation couldn’t be completed. (TextRecognition.CRImageReaderError error 1.)"]
    )

    private func blankImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }

    /// A degraded system Neural Engine fails every `.accurate` request. The
    /// capture must still produce text by degrading to the `.fast` level
    /// instead of surfacing the error to the user.
    func testAccurateFailureFallsBackToFast() async throws {
        let image = try blankImage()
        let fastRegion = TextRegion(text: "fast", boundingBox: .zero, confidence: 1)
        let levels = Locked<[RecognitionLevel]>([])

        let regions = try await TextRecognizer.recognize(
            image: image,
            languages: nil,
            level: .accurate,
            detectURLs: false,
            usesLanguageCorrection: false
        ) { _, _, level, _, correction in
            XCTAssertFalse(correction)
            levels.withLock { $0.append(level) }
            switch level {
            case .accurate:
                throw Self.accurateEngineError
            case .fast:
                return [fastRegion]
            }
        }

        XCTAssertEqual(levels.value, [.accurate, .fast])
        XCTAssertEqual(regions.map(\.text), ["fast"])
    }

    /// `.fast` can't read CJK, so falling back would hand the user garbage.
    /// Without fallback support the original accurate error must surface.
    func testNoFallbackWhenFastCannotReadUserLanguages() async throws {
        let image = try blankImage()
        let levels = Locked<[RecognitionLevel]>([])

        do {
            _ = try await TextRecognizer.recognize(
                image: image,
                languages: nil,
                level: .accurate,
                detectURLs: false,
                allowsFastFallback: { false }
            ) { _, _, level, _, _ in
                levels.withLock { $0.append(level) }
                throw Self.accurateEngineError
            }
            XCTFail("Expected the accurate failure to propagate")
        } catch {
            XCTAssertEqual((error as NSError).domain, "TextRecognition.CRImageReaderError")
        }

        XCTAssertEqual(levels.value, [.accurate])
    }

    func testFastSupportsOnlyLatinScriptLanguages() {
        let fast = ["en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR"]
        XCTAssertTrue(TextRecognizer.fastSupports(["en-GB", "de-CH"], fastLanguages: fast))
        XCTAssertFalse(TextRecognizer.fastSupports(["zh-Hans-CN"], fastLanguages: fast))
        XCTAssertFalse(TextRecognizer.fastSupports(["en-US", "ja-JP"], fastLanguages: fast))
        XCTAssertFalse(TextRecognizer.fastSupports(["ko-KR"], fastLanguages: []))
    }

    /// A successful `.accurate` request must not pay for a second pass.
    func testAccurateSuccessDoesNotFallBack() async throws {
        let image = try blankImage()
        let accurateRegion = TextRegion(text: "accurate", boundingBox: .zero, confidence: 1)
        let levels = Locked<[RecognitionLevel]>([])

        let regions = try await TextRecognizer.recognize(
            image: image,
            languages: nil,
            level: .accurate,
            detectURLs: false
        ) { _, _, level, _, correction in
            XCTAssertTrue(correction)
            levels.withLock { $0.append(level) }
            return [accurateRegion]
        }

        XCTAssertEqual(levels.value, [.accurate])
        XCTAssertEqual(regions.map(\.text), ["accurate"])
    }

    /// `.fast` is already the fallback, so its failure is the real error and
    /// must propagate rather than being retried or masked.
    func testFastFailurePropagatesWithoutRetry() async throws {
        let image = try blankImage()
        let levels = Locked<[RecognitionLevel]>([])

        do {
            _ = try await TextRecognizer.recognize(
                image: image,
                languages: nil,
                level: .fast,
                detectURLs: false
            ) { _, _, level, _, _ in
                levels.withLock { $0.append(level) }
                throw Self.accurateEngineError
            }
            XCTFail("Expected the fast-level failure to propagate")
        } catch {
            XCTAssertEqual((error as NSError).domain, "TextRecognition.CRImageReaderError")
        }

        XCTAssertEqual(levels.value, [.fast])
    }

    /// When the fallback fails too, the reported error must stay the original
    /// `.accurate` failure so the user still sees the real cause.
    func testFallbackFailureReportsOriginalError() async throws {
        let image = try blankImage()
        let levels = Locked<[RecognitionLevel]>([])

        do {
            _ = try await TextRecognizer.recognize(
                image: image,
                languages: nil,
                level: .accurate,
                detectURLs: false
            ) { _, _, level, _, _ in
                levels.withLock { $0.append(level) }
                if level == .fast {
                    throw NSError(domain: "TextRecognition.FastFailure", code: 7)
                }
                throw Self.accurateEngineError
            }
            XCTFail("Expected recognition to fail")
        } catch {
            XCTAssertEqual((error as NSError).domain, "TextRecognition.CRImageReaderError")
        }

        XCTAssertEqual(levels.value, [.accurate, .fast])
    }
}

/// Minimal lock box so the injected runners can record call arguments from
/// Vision's background callback without tripping strict concurrency.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func withLock(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}
