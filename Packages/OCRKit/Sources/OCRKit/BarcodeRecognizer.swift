import CoreGraphics
import Foundation
import Vision

/// Reads QR codes with Apple Vision.
public enum BarcodeRecognizer {
    /// Returns one region per QR code, sorted top-to-bottom then left-to-right.
    /// `text` is the payload; boxes are in image pixels with a top-left origin.
    public static func detectQRCodes(in image: CGImage) async throws -> [TextRegion] {
        try await withCheckedThrowingContinuation { continuation in
            // perform blocks; keep it off the Swift concurrency thread pool.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try performDetection(in: image) })
            }
        }
    }

    private static func performDetection(in image: CGImage) throws -> [TextRegion] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])

        let imageSize = CGSize(width: image.width, height: image.height)
        return regions(from: request.results ?? [], imageSize: imageSize)
    }

    /// Maps `VNBarcodeObservation`s into sorted pixel-coordinate QR `[TextRegion]`s.
    static func regions(
        from observations: [VNBarcodeObservation],
        imageSize: CGSize
    ) -> [TextRegion] {
        observations
            .compactMap { observation in
                guard let payload = observation.payloadStringValue, !payload.isEmpty else { return nil }
                return TextRegion(
                    text: payload,
                    boundingBox: TextRecognizer.pixelRect(fromVision: observation.boundingBox, imageSize: imageSize),
                    confidence: observation.confidence,
                    isURL: isWebURL(payload),
                    isQRCode: true
                )
            }
            .sorted { ($0.boundingBox.minY, $0.boundingBox.minX) < ($1.boundingBox.minY, $1.boundingBox.minX) }
    }

    static func isWebURL(_ payload: String) -> Bool {
        // Fast ASCII prefix rejection before URL parsing.
        let utf8 = payload.utf8
        guard utf8.count >= 8 else { return false }
        var it = utf8.makeIterator()
        guard let b0 = it.next(), (b0 == 0x68 || b0 == 0x48),
              let b1 = it.next(), (b1 == 0x74 || b1 == 0x54),
              let b2 = it.next(), (b2 == 0x74 || b2 == 0x54),
              let b3 = it.next(), (b3 == 0x70 || b3 == 0x50),
              let b4 = it.next() else { return false }
        let colon: UInt8
        if b4 == 0x73 || b4 == 0x53 {
            guard let next = it.next() else { return false }
            colon = next
        } else {
            colon = b4
        }
        guard colon == 0x3A, it.next() == 0x2F, it.next() == 0x2F else { return false }
        guard let url = URL(string: payload),
              let scheme = url.scheme?.lowercased(),
              let host = url.host(), !host.isEmpty else { return false }
        return scheme == "http" || scheme == "https"
    }
}
