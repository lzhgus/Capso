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
        return (request.results ?? [])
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
        guard let url = URL(string: payload),
              let scheme = url.scheme?.lowercased(),
              let host = url.host(), !host.isEmpty else { return false }
        return scheme == "http" || scheme == "https"
    }
}
