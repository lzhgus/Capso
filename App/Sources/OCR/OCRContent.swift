import CoreGraphics
import Foundation
import OCRKit

/// Printed text and QR codes read from one image in a single Vision image-upload pass.
enum OCRContent {
    /// Reads printed text and QR codes in ONE `VNImageRequestHandler.perform([barcodeRequest, textRequest])`
    /// pass (eliminating duplicate 5K `CGImage` decodes/uploads into Vision).
    /// A failure on one side is only reported when the other found nothing.
    static func recognize(image: CGImage, detectURLs: Bool) async throws -> [TextRegion] {
        if await OCRProcessFallback.isUsingFreshProcessFallback() {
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

        let partial = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(
                includeText: true,
                includeBarcodes: true,
                includeSensitiveData: false,
                detectURLs: detectURLs
            )
        )

        let codes = partial.result.barcodeRegions
        guard let textError = partial.textError else {
            return merge(text: partial.result.textRegions, codes: codes)
        }

        do {
            let recovered = try await OCRProcessFallback.recoverTextAfterPrimaryFailure(
                image: image,
                detectURLs: detectURLs,
                primaryError: textError
            )
            return merge(text: recovered, codes: codes)
        } catch {
            guard !codes.isEmpty else { throw error }
            return merge(text: [], codes: codes)
        }
    }

    /// Text first, then one region per distinct payload. Text "read" from the modules
    /// of a code is noise and is dropped.
    static func merge(text: [TextRegion], codes: [TextRegion]) -> [TextRegion] {
        guard !codes.isEmpty else { return text }
        var result: [TextRegion] = []
        result.reserveCapacity(text.count + codes.count)
        for line in text {
            let center = CGPoint(x: line.boundingBox.midX, y: line.boundingBox.midY)
            let isNoiseInsideCode = codes.contains { code in
                code.boundingBox.contains(center) && line.boundingBox.width <= code.boundingBox.width * 1.1
            }
            if !isNoiseInsideCode {
                result.append(line)
            }
        }
        var payloads = Set<String>(minimumCapacity: codes.count)
        for code in codes where payloads.insert(code.text).inserted {
            result.append(code)
        }
        return result
    }

    struct Link: Identifiable, Sendable {
        let url: URL
        let isQRCode: Bool
        var id: URL { url }
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// A printed line may contain several links. A QR payload must itself be a web URL.
    static func links(in regions: [TextRegion], detectLinks: Bool) -> [Link] {
        guard detectLinks else { return [] }
        var links: [Link] = []
        var indexByURL: [URL: Int] = [:]

        func append(_ text: String, isQRCode: Bool) {
            guard !text.contains(where: \.isWhitespace), let url = URL(string: text),
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let host = url.host, !host.isEmpty else { return }
            if let index = indexByURL[url] {
                // Keep the reading order and the QR badge when the URL is also printed.
                if isQRCode { links[index] = Link(url: url, isQRCode: true) }
            } else {
                indexByURL[url] = links.count
                links.append(Link(url: url, isQRCode: isQRCode))
            }
        }

        for region in regions {
            if region.isQRCode {
                append(region.text, isQRCode: true)
            } else if region.isURL, let linkDetector {
                let line = region.text as NSString
                for match in linkDetector.matches(in: region.text, range: NSRange(location: 0, length: line.length)) {
                    append(line.substring(with: match.range), isQRCode: false)
                }
            }
        }
        return links
    }

    /// Initial editor text. Payloads that are also printed in the image appear once.
    static func joinedText(_ regions: [TextRegion], separator: String) -> String {
        guard !regions.isEmpty else { return "" }
        var printedParts: [String] = []
        var qrParts: [String] = []
        printedParts.reserveCapacity(regions.count)
        for region in regions {
            if region.isQRCode {
                qrParts.append(region.text)
            } else {
                printedParts.append(region.text)
            }
        }
        let printed = printedParts.joined(separator: separator)
        guard !qrParts.isEmpty else { return printed }
        var combined: [String] = []
        combined.reserveCapacity(qrParts.count + 1)
        if !printed.isEmpty {
            combined.append(printed)
        }
        for payload in qrParts where !payload.isEmpty && !printed.contains(payload) {
            combined.append(payload)
        }
        return combined.joined(separator: separator)
    }
}
