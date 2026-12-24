import AppKit
import CapsoTestSupport
import UniformTypeIdentifiers
import Testing
@testable import SharedKit

@Suite("ImageFileWriter")
struct ImageFileWriterTests {
    @Test("matches container format for standard extensions and falls back to PNG", arguments: [
        ("photo.png", UTType.png.identifier),
        ("photo.jpg", UTType.jpeg.identifier),
        ("photo.tiff", UTType.tiff.identifier),
        ("photo.gif", UTType.gif.identifier),
        ("photo.xyz", UTType.png.identifier),
    ])
    func matchesFormatForExtension(filename: String, expectedUTI: String) throws {
        let image = try makeSolidImage(width: 4, height: 4, red: 0.1, green: 0.7, blue: 0.3)
        let url = URL(fileURLWithPath: "/tmp/\(filename)")

        let data = try #require(ImageFileWriter.data(from: image, matchingFormatOf: url))

        #expect(encodedFormatUTI(data) == expectedUTI)
    }

    @Test("matches HEIC format for .heic and .heif URLs when an encoder is available", arguments: ["photo.heic", "photo.heif"])
    func matchesHEICFormatWhenEncoderAvailable(filename: String) throws {
        let image = try makeSolidImage(width: 4, height: 4, red: 0.1, green: 0.7, blue: 0.3)
        let url = URL(fileURLWithPath: "/tmp/\(filename)")

        guard let data = ImageFileWriter.data(from: image, matchingFormatOf: url) else {
            // Some Intel Macs lack an HEVC encoder; skip rather than fail the suite.
            return
        }

        #expect(encodedFormatUTI(data) == UTType.heic.identifier)
    }

    @Test("honours the requested quality for lossy destinations")
    func honoursQualityForLossyDestinations() throws {
        let image = try makeSolidImage(width: 128, height: 128, red: 0.1, green: 0.7, blue: 0.3)
        let url = URL(fileURLWithPath: "/tmp/photo.jpg")

        let low = try #require(ImageFileWriter.data(from: image, matchingFormatOf: url, quality: 0.3))
        let high = try #require(ImageFileWriter.data(from: image, matchingFormatOf: url, quality: 1))

        #expect(low.count < high.count)
    }
}
