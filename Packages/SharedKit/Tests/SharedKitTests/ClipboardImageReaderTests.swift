import AppKit
import CapsoTestSupport
import Testing
@testable import SharedKit

@Suite("ClipboardImageReader")
struct ClipboardImageReaderTests {
    @Test("reads image objects from the pasteboard")
    func readsImageObjects() throws {
        let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
        let image = try makeSolidImage(width: 7, height: 5, red: 0.2, green: 0.4, blue: 0.8)
        pasteboard.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])

        let result = try #require(ClipboardImageReader.image(from: pasteboard))

        #expect(result.width == 7)
        #expect(result.height == 5)
    }

    @Test("reads image file URLs from the pasteboard")
    func readsImageFileURLs() throws {
        try withTemporaryDirectory(prefix: "capso-clipboard") { dir in
            let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
            let image = try makeSolidImage(width: 9, height: 4, red: 0.2, green: 0.4, blue: 0.8)
            let url = dir.url(named: "sample.png")
            try #require(ImageUtilities.pngData(from: image)).write(to: url)
            pasteboard.writeObjects([url as NSURL])

            let result = try #require(ClipboardImageReader.image(from: pasteboard))

            #expect(result.width == 9)
            #expect(result.height == 4)
        }
    }

    @Test("returns nil when the pasteboard has no image")
    func returnsNilWithoutImage() throws {
        let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
        pasteboard.setString("not an image", forType: .string)

        #expect(ClipboardImageReader.image(from: pasteboard) == nil)
    }

    @Test("imageAsync does not mix with a newer clipboard image copied during background decode")
    @MainActor
    func imageAsyncDoesNotReturnNewerClipboardImageAfterChange() async throws {
        let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
        // Clipboard A contains corrupted PNG data.
        pasteboard.setData(Data([0x00, 0x01, 0x02, 0x03]), forType: .png)
        let imageB = try makeSolidImage(width: 15, height: 11, red: 0.2, green: 0.4, blue: 0.8)
        let imageBNS = NSImage(cgImage: imageB, size: NSSize(width: imageB.width, height: imageB.height))
        nonisolated(unsafe) let targetPasteboard = pasteboard

        let result = await ClipboardImageReader.imageAsync(
            from: pasteboard,
            priority: .userInitiated
        ) { _, _ in
            // Simulate user copying valid image B while A is being decoded off-main-thread.
            await MainActor.run {
                targetPasteboard.clearContents()
                targetPasteboard.writeObjects([imageBNS])
            }
            return nil
        }

        #expect(result == nil)
    }

    @Test("imageAsync snapshots highest-priority PNG without materializing lazy TIFF")
    @MainActor
    func imageAsyncDoesNotMaterializeLowerPriorityTIFFWhenPNGSucceeds() async throws {
        let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
        let image = try makeSolidImage(width: 13, height: 9, red: 0.2, green: 0.4, blue: 0.8)
        let pngData = try #require(ImageUtilities.pngData(from: image))
        let provider = TrackingPasteboardProvider(pngData: pngData)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.png, .tiff])
        pasteboard.writeObjects([item])

        let decoded = try #require(await ClipboardImageReader.imageAsync(from: pasteboard))

        #expect(decoded.width == 13)
        #expect(decoded.height == 9)
        #expect(provider.requestedTypes == [.png])
    }
}

private final class TrackingPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    let pngData: Data
    private(set) var requestedTypes: [NSPasteboard.PasteboardType] = []

    init(pngData: Data) {
        self.pngData = pngData
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        requestedTypes.append(type)
        if type == .png {
            item.setData(pngData, forType: .png)
        }
    }
}
