import CoreImage
import CoreImage.CIFilterBuiltins
import XCTest
@testable import OCRKit

final class BarcodeRecognizerTests: XCTestCase {
    /// White canvas with the QR code for `payload` (if any) drawn at `rect`, top-left origin.
    private func makeImage(payload: String?, rect: CGRect = .zero) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        if let payload {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(payload.utf8)
            let output = try XCTUnwrap(filter.outputImage)
            let code = try XCTUnwrap(CIContext().createCGImage(output, from: output.extent))
            context.interpolationQuality = .none
            context.draw(code, in: CGRect(x: rect.minX, y: 600 - rect.maxY, width: rect.width, height: rect.height))
        }
        return try XCTUnwrap(context.makeImage())
    }

    func testReadsURLAndPlainTextCodes() async throws {
        let rect = CGRect(x: 450, y: 60, width: 250, height: 250)
        for (payload, isURL) in [("https://example.com/path?q=1", true), ("Table 12, 你好", false)] {
            let regions = try await BarcodeRecognizer.detectQRCodes(in: makeImage(payload: payload, rect: rect))
            XCTAssertEqual(regions.map(\.text), [payload])
            let region = try XCTUnwrap(regions.first)
            XCTAssertTrue(region.isQRCode)
            XCTAssertEqual(region.isURL, isURL, payload)
            XCTAssertTrue(rect.insetBy(dx: -5, dy: -5).contains(region.boundingBox), "\(region.boundingBox)")
            XCTAssertGreaterThan(region.boundingBox.width, 180)
        }
    }

    func testBlankImageHasNoCodes() async throws {
        let regions = try await BarcodeRecognizer.detectQRCodes(in: makeImage(payload: nil))
        XCTAssertTrue(regions.isEmpty)
    }

    func testOnlyWebAddressesAreURLs() {
        XCTAssertTrue(BarcodeRecognizer.isWebURL("HTTP://example.com"))
        for payload in ["https://", "javascript:alert(1)", "file:///etc/hosts", "mailto:a@b.com", "example.com"] {
            XCTAssertFalse(BarcodeRecognizer.isWebURL(payload), payload)
        }
    }

    func testTextRegionsAreNotCodesByDefault() {
        XCTAssertFalse(TextRegion(text: "a", boundingBox: .zero, confidence: 1).isQRCode)
    }
}
