// Packages/OCRKit/Tests/OCRKitTests/VisionImageAnalyzerTests.swift

import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import os
import Testing
import Vision
@testable import OCRKit

@Suite("VisionImageAnalyzer", .serialized)
struct VisionImageAnalyzerTests {

    private static let crImageReaderError = NSError(
        domain: "TextRecognition.CRImageReaderError",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "The operation couldn’t be completed. (TextRecognition.CRImageReaderError error 1.)"]
    )

    /// Renders a composite screenshot containing printed text, a URL, a sensitive email, and a real QR code.
    private static func makeCompositeImage(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let scale = CGFloat(width) / 1280.0
        let font = CTFontCreateWithName("Helvetica" as CFString, max(24, 34 * scale), nil)
        let lines = [
            "Capso Unified Vision OCR Pipeline",
            "Contact jane.doe@example.com for details",
            "Docs https://capso.app/docs/guide",
        ]
        for (idx, text) in lines.enumerated() {
            let attr = NSAttributedString(
                string: text,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )
            let line = CTLineCreateWithAttributedString(attr)
            context.textPosition = CGPoint(
                x: 60 * scale,
                y: CGFloat(height) - (140 + CGFloat(idx) * 90) * scale
            )
            CTLineDraw(line, context)
        }

        // Draw a crisp QR code in the lower-right quadrant.
        let qrFilter = CIFilter.qrCodeGenerator()
        qrFilter.message = Data("https://capso.app/qr".utf8)
        let qrOutput = try #require(qrFilter.outputImage)
        let qrImage = try #require(CIContext().createCGImage(qrOutput, from: qrOutput.extent))
        context.interpolationQuality = .none
        let qrSize = 260 * scale
        context.draw(
            qrImage,
            in: CGRect(
                x: CGFloat(width) - qrSize - 80 * scale,
                y: 80 * scale,
                width: qrSize,
                height: qrSize
            )
        )

        return try #require(context.makeImage())
    }

    @Test("Single-pass VisionImageAnalyzer matches TextRecognizer, BarcodeRecognizer, and SensitiveDataDetector")
    func singlePassParityAcrossAllThreeOutputs() async throws {
        let image = try Self.makeCompositeImage(width: 1280, height: 720)

        let baselineText = try await TextRecognizer.recognize(image: image, languages: ["en-US"], level: .accurate, detectURLs: true)
        let baselineCodes = try await BarcodeRecognizer.detectQRCodes(in: image)
        let baselineSensitive = try await SensitiveDataDetector.detectRegions(in: image, languages: ["en-US"], level: .accurate)

        let unified = try await VisionImageAnalyzer.analyze(
            image: image,
            options: VisionImageAnalysisOptions(
                includeText: true,
                includeBarcodes: true,
                includeSensitiveData: true,
                detectURLs: true,
                languages: ["en-US"],
                level: .accurate,
                usesLanguageCorrection: false
            )
        )

        #expect(!unified.textRegions.isEmpty)
        #expect(unified.textRegions.contains { $0.text.contains("Capso") })
        #expect(unified.textRegions.contains { $0.isURL && $0.text.contains("https://capso.app/docs/guide") })
        #expect(unified.barcodeRegions.map(\.text) == baselineCodes.map(\.text))
        #expect(unified.barcodeRegions.allSatisfy { $0.isQRCode })
        #expect(unified.sensitiveRegions.map(\.kind) == baselineSensitive.map(\.kind))
        #expect(unified.sensitiveRegions.map(\.matchedText) == baselineSensitive.map(\.matchedText))
        #expect(unified.sensitiveRegions.first?.matchedText.contains("jane.doe@example.com") == true)

        // Verify exact-box bounding box parity with standalone SensitiveDataDetector.
        let unifiedBox = try #require(unified.sensitiveRegions.first?.boundingBox)
        let baselineBox = try #require(baselineSensitive.first?.boundingBox)
        #expect(abs(unifiedBox.minX - baselineBox.minX) <= 4)
        #expect(abs(unifiedBox.maxX - baselineBox.maxX) <= 4)
        #expect(abs(unifiedBox.minY - baselineBox.minY) <= 4)
        #expect(abs(unifiedBox.maxY - baselineBox.maxY) <= 4)
        #expect(!baselineText.isEmpty)
    }

    @Test("Combines barcode and text requests in a single perform([barcodeRequest, textRequest]) batch")
    func executesBothRequestsInSingleBatch() async throws {
        let image = try Self.makeCompositeImage(width: 256, height: 256)
        let batchSizes = OSAllocatedUnfairLock(initialState: [Int]())

        let partial = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true, includeSensitiveData: true),
            performRequests: { _, batch in
                let count = batch.count
                batchSizes.withLock { $0.append(count) }
            }
        )

        #expect(partial.textError == nil)
        #expect(partial.barcodeError == nil)
        #expect(batchSizes.withLock { $0 } == [2])
    }

    @Test("Degraded ANE retries fast level on same pass and preserves barcodes on failure")
    func degradedANEFallbackAndPartialRecovery() async throws {
        let image = try Self.makeCompositeImage(width: 256, height: 256)
        let seenLevels = OSAllocatedUnfairLock(initialState: [VNRequestTextRecognitionLevel]())

        // 1. Accurate throws -> fast retry succeeds
        let recovered = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true, level: .accurate),
            allowsFastFallback: { true },
            performRequests: { _, batch in
                if let textReq = batch.compactMap({ $0 as? VNRecognizeTextRequest }).first {
                    let level = textReq.recognitionLevel
                    seenLevels.withLock { $0.append(level) }
                    if level == .accurate {
                        throw Self.crImageReaderError
                    }
                }
            }
        )
        #expect(recovered.textError == nil)
        #expect(seenLevels.withLock { $0 } == [.accurate, .fast])

        // 2. No fast fallback -> analyzeBestEffort returns textError without throwing away partial result
        let partialFail = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true, level: .accurate),
            allowsFastFallback: { false },
            performRequests: { _, batch in
                if batch.contains(where: { $0 is VNRecognizeTextRequest }) {
                    throw Self.crImageReaderError
                }
            }
        )
        #expect((partialFail.textError as NSError?)?.domain == "TextRecognition.CRImageReaderError")
    }

    @Test("Preserves barcodeError independently when both barcode and text fail and fast text fallback succeeds")
    func preservesBarcodeErrorWhenBothFailAndFastFallbackSucceeds() async throws {
        let image = try Self.makeCompositeImage(width: 256, height: 256)
        let barcodeErr = NSError(
            domain: "VisionBarcodeTest",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "Simulated barcode failure"]
        )
        let seenLevels = OSAllocatedUnfairLock(initialState: [VNRequestTextRecognitionLevel]())

        let partial = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true, level: .accurate),
            allowsFastFallback: { true },
            performRequests: { _, batch in
                if let barcodeReq = batch.compactMap({ $0 as? VNDetectBarcodesRequest }).first,
                   let textReq = batch.compactMap({ $0 as? VNRecognizeTextRequest }).first {
                    let level = textReq.recognitionLevel
                    seenLevels.withLock { $0.append(level) }
                    barcodeReq.completionHandler?(barcodeReq, barcodeErr)
                    textReq.completionHandler?(textReq, Self.crImageReaderError)
                    throw Self.crImageReaderError
                }
                if let textReq = batch.compactMap({ $0 as? VNRecognizeTextRequest }).first {
                    let level = textReq.recognitionLevel
                    seenLevels.withLock { $0.append(level) }
                    // Fast fallback succeeds cleanly.
                }
            }
        )

        #expect(seenLevels.withLock { $0 } == [.accurate, .fast])
        #expect(partial.textError == nil)
        #expect((partial.barcodeError as NSError?)?.domain == "VisionBarcodeTest")
        #expect((partial.barcodeError as NSError?)?.code == 42)
        #expect(partial.result.barcodeRegions.isEmpty)
    }

    @Test("Requests and cancellation state deallocate cleanly without retain cycles")
    func noRetainCyclesAfterAnalyze() async throws {
        let image = try Self.makeCompositeImage(width: 128, height: 128)
        let probe = WeakMultiVisionProbe()

        _ = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true),
            onRequestsCreated: { requests, state in
                probe.record(requests: requests, state: state)
            },
            performRequests: { _, _ in }
        )

        #expect(await probe.waitForDeallocation())
    }

    @Test("Benchmark BEFORE (3 separate Vision passes on 5K image) vs AFTER (1 unified VNImageRequestHandler pass)")
    func benchmark5KMultiPassVsSinglePass() async throws {
        // Real 5K Retina canvas (5120x2880 = ~59 MB uncompressed RGBA)
        let image5K = try Self.makeCompositeImage(width: 5120, height: 2880)

        // Warmup Vision models
        _ = try await VisionImageAnalyzer.analyze(
            image: image5K,
            options: VisionImageAnalysisOptions(
                includeText: true,
                includeBarcodes: true,
                includeSensitiveData: true,
                languages: ["en-US"],
                level: .accurate
            )
        )

        let iterations = 3
        let clock = ContinuousClock()

        // BEFORE (3-pass): TextRecognizer + BarcodeRecognizer + SensitiveDataDetector (3 separate VNImageRequestHandlers + 2 text passes)
        let before3Start = clock.now
        var before3Total = 0
        for _ in 0..<iterations {
            let text = try await TextRecognizer.recognize(image: image5K, languages: ["en-US"], level: .accurate, detectURLs: true)
            let qr = try await BarcodeRecognizer.detectQRCodes(in: image5K)
            let sensitive = try await SensitiveDataDetector.detectRegions(in: image5K, languages: ["en-US"], level: .accurate)
            before3Total += text.count + qr.count + sensitive.count
        }
        let before3Elapsed = clock.now - before3Start
        let before3Ms = (Double(before3Elapsed.components.seconds) * 1000.0 + Double(before3Elapsed.components.attoseconds) / 1e15) / Double(iterations)

        // AFTER (1-pass, all 3 outputs): ONE VNImageRequestHandler.perform([barcodeRequest, textRequest]) + observation reuse
        let after3Start = clock.now
        var after3Total = 0
        for _ in 0..<iterations {
            let unified = try await VisionImageAnalyzer.analyze(
                image: image5K,
                options: VisionImageAnalysisOptions(
                    includeText: true,
                    includeBarcodes: true,
                    includeSensitiveData: true,
                    detectURLs: true,
                    languages: ["en-US"],
                    level: .accurate,
                    usesLanguageCorrection: false
                )
            )
            after3Total += unified.textRegions.count + unified.barcodeRegions.count + unified.sensitiveRegions.count
        }
        let after3Elapsed = clock.now - after3Start
        let after3Ms = (Double(after3Elapsed.components.seconds) * 1000.0 + Double(after3Elapsed.components.attoseconds) / 1e15) / Double(iterations)

        // BEFORE (2-pass OCR+QR as in OCRContent): TextRecognizer + BarcodeRecognizer (2 separate 5K VNImageRequestHandlers)
        let before2Start = clock.now
        for _ in 0..<iterations {
            async let qr = BarcodeRecognizer.detectQRCodes(in: image5K)
            let text = try await TextRecognizer.recognize(image: image5K, languages: ["en-US"], level: .accurate, detectURLs: true)
            _ = try await qr.count + text.count
        }
        let before2Elapsed = clock.now - before2Start
        let before2Ms = (Double(before2Elapsed.components.seconds) * 1000.0 + Double(before2Elapsed.components.attoseconds) / 1e15) / Double(iterations)

        // AFTER (1-pass OCR+QR): ONE VNImageRequestHandler.perform([barcodeRequest, textRequest])
        let after2Start = clock.now
        for _ in 0..<iterations {
            let unified = try await VisionImageAnalyzer.analyze(
                image: image5K,
                options: VisionImageAnalysisOptions(
                    includeText: true,
                    includeBarcodes: true,
                    includeSensitiveData: false,
                    detectURLs: true,
                    languages: ["en-US"],
                    level: .accurate
                )
            )
            _ = unified.textRegions.count + unified.barcodeRegions.count
        }
        let after2Elapsed = clock.now - after2Start
        let after2Ms = (Double(after2Elapsed.components.seconds) * 1000.0 + Double(after2Elapsed.components.attoseconds) / 1e15) / Double(iterations)

        print(String(format: "[BENCH][OCRKit][5K Unified 3-in-1 (OCR+QR+Redact)] BEFORE(3-pass)=%.2f ms vs AFTER(1-pass)=%.2f ms (%.2fx speedup)", before3Ms, after3Ms, before3Ms / max(after3Ms, 0.001)))
        print(String(format: "[BENCH][OCRKit][5K Unified 2-in-1 (OCR+QR)]        BEFORE(2-pass)=%.2f ms vs AFTER(1-pass)=%.2f ms (%.2fx speedup)", before2Ms, after2Ms, before2Ms / max(after2Ms, 0.001)))
        #expect(before3Total > 0 && after3Total > 0)
        #expect(after3Ms < before3Ms)
    }
}

private final class WeakMultiVisionProbe: @unchecked Sendable {
    private struct WeakBox { weak var req: VNRequest? }
    private let lock = NSLock()
    private var requests: [WeakBox] = []
    private weak var state: VisionRequestCancellationState?

    func record(requests: [VNRequest], state: VisionRequestCancellationState) {
        lock.withLock {
            self.requests = requests.map { WeakBox(req: $0) }
            self.state = state
        }
    }

    var isDeallocated: Bool {
        lock.withLock {
            requests.allSatisfy { $0.req == nil } && state == nil
        }
    }

    func waitForDeallocation(timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if isDeallocated { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return isDeallocated
    }
}
