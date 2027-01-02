import CoreGraphics
import Foundation
import OCRKit
import TranslationKit

/// Printed text and QR codes read from one image.
enum OCRContent {
    /// Reads both at once. A failure on one side is only reported when the other found nothing.
    static func recognize(image: CGImage, detectURLs: Bool) async throws -> [TextRegion] {
        async let detectedCodes = try? BarcodeRecognizer.detectQRCodes(in: image)
        let text: [TextRegion]
        do {
            text = try await OCRProcessFallback.recognize(image: image, detectURLs: detectURLs)
        } catch {
            guard let codes = await detectedCodes, !codes.isEmpty else { throw error }
            return merge(text: [], codes: codes)
        }
        return merge(text: text, codes: await detectedCodes ?? [])
    }

    /// Text first, then one region per distinct payload. Text "read" from the modules
    /// of a code is noise and is dropped.
    static func merge(text: [TextRegion], codes: [TextRegion]) -> [TextRegion] {
        let printed = text.filter { line in
            let center = CGPoint(x: line.boundingBox.midX, y: line.boundingBox.midY)
            return !codes.contains { code in
                code.boundingBox.contains(center) && line.boundingBox.width <= code.boundingBox.width * 1.1
            }
        }
        var payloads = Set<String>()
        return printed + codes.filter { payloads.insert($0.text).inserted }
    }

    /// Keep QR payloads out of paragraph detection and append each unprinted payload once.
    static func layout(_ regions: [TextRegion], keepLineBreaks: Bool) -> (
        text: String, keptOriginalLines: Bool, spans: [(region: TextRegion, range: NSRange)]
    ) {
        let printed = regions.filter { !$0.isQRCode }
        let result = TranslationTextLayout.tidy(printed.map {
            TranslationTextLine(text: $0.text, frame: $0.boundingBox)
        }, keepLineBreaks: keepLineBreaks)
        var text = result.text
        var spans = result.spans.map { (printed[$0.source], $0.range) }
        for code in regions where code.isQRCode && !result.text.contains(code.text) {
            if !text.isEmpty { text += "\n" }
            spans.append((code, NSRange(location: text.utf16.count, length: code.text.utf16.count)))
            text += code.text
        }
        return (text, result.keptOriginalLines, spans)
    }
}
