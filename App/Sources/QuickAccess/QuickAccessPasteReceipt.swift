import AppKit
import CryptoKit
import ImageIO

/// A receiving app can confirm an attachment by publishing a receipt for the
/// exact pasted bytes. Reading the clipboard never closes a card.
@MainActor
struct QuickAccessPasteReceipt {
    struct FileDigests: Sendable {
        let named: String
        let raw: String
    }

    private enum Content: Sendable {
        case data(Data)
        case file(URL, matchName: Bool)

        func digests() throws -> [String] {
            switch self {
            case .data(let data):
                return [Self.hex(SHA256.hash(data: data)), Self.opaquePixelDigest(data)].compactMap { $0 }
            case .file(let url, let matchName):
                let digests = try Self.fileDigests(at: url)
                return [matchName ? digests.named : digests.raw]
            }
        }

        static func fileDigests(at url: URL) throws -> FileDigests {
            var named = SHA256()
            named.update(data: Data("file:\(url.lastPathComponent.precomposedStringWithCanonicalMapping)\u{0}".utf8))
            var raw = SHA256()
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
                try Task.checkCancellation()
                named.update(data: bytes)
                raw.update(data: bytes)
            }
            return FileDigests(named: hex(named.finalize()), raw: hex(raw.finalize()))
        }

        /// The browser may encode the same clipboard image as a different PNG.
        /// Only opaque, unscaled sRGB pixels are compared across encodings.
        private static func opaquePixelDigest(_ data: Data) -> String? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  image.width > 0, image.height > 0, image.width <= 16_777_216 / image.height,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                      bytesPerRow: image.width * 4, space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ), let pixels = context.data else { return nil }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.setBlendMode(.copy)
            context.draw(image, in: bounds)
            let bytes = UnsafeRawBufferPointer(start: pixels, count: image.width * image.height * 4)
            guard stride(from: 3, to: bytes.count, by: 4).allSatisfy({ bytes[$0] == 255 }) else { return nil }
            var hash = SHA256()
            hash.update(data: Data("srgba:\(image.width)x\(image.height):".utf8))
            hash.update(bufferPointer: bytes)
            return hex(hash.finalize())
        }

        private static func hex(_ digest: SHA256.Digest) -> String {
            digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Receipt: Decodable {
        let nonce: UUID
        let pastedAt: Double
        let attachmentID: String
    }

    private struct Offer: Codable {
        let nonce: UUID
        let offeredAt: Double
    }

    private let pasteboard: NSPasteboard
    private let changeCount: Int
    private let offeredAt: Double
    private let content: Content
    private let preparedRecordingDigest: String?
    private let receiptDirectory: URL

    init?(
        pasteboard: NSPasteboard = .general,
        recordingURL: URL? = nil,
        imageFileURL: URL? = nil,
        preparedRecordingDigest: String? = nil,
        matchRecordingName: Bool = false,
        receiptDirectory: URL = URL.applicationSupportDirectory
            .appending(path: "com.awesomemacapps.capso/PasteReceipts", directoryHint: .isDirectory)
    ) {
        let count = pasteboard.changeCount
        if let fileURL = imageFileURL ?? recordingURL {
            let clipboardFiles = pasteboard.pasteboardItems?.compactMap { item in
                item.string(forType: .fileURL).flatMap(URL.init(string:))?.standardizedFileURL
            } ?? []
            guard clipboardFiles.contains(fileURL.standardizedFileURL) else { return nil }
            content = .file(fileURL, matchName: imageFileURL != nil || matchRecordingName)
        } else {
            let imageTypes: [NSPasteboard.PasteboardType] = [.png, .init("public.jpeg"), .tiff]
            guard let data = imageTypes.lazy.compactMap({ pasteboard.data(forType: $0) }).first else { return nil }
            content = .data(data)
        }
        guard count == pasteboard.changeCount else { return nil }
        self.pasteboard = pasteboard
        self.preparedRecordingDigest = recordingURL == nil ? nil : preparedRecordingDigest
        self.receiptDirectory = receiptDirectory
        changeCount = count
        offeredAt = Date().timeIntervalSince1970 * 1_000
    }

    static func prepareRecordingDigests(for url: URL) async -> FileDigests? {
        await Task.detached(priority: .utility) {
            try? Content.fileDigests(at: url)
        }.value
    }

    func waitForConfirmation(while shouldContinue: () -> Bool) async -> Bool {
        let digests: [String]
        if let preparedRecordingDigest {
            digests = [preparedRecordingDigest]
        } else {
            let hashing = Task.detached(priority: .utility) { [content] in try content.digests() }
            guard let computed = try? await hashing.value else { return false }
            digests = computed
        }
        guard shouldContinue(), pasteboard.changeCount == changeCount else { return false }
        let offer = Offer(nonce: UUID(), offeredAt: offeredAt)
        let offerURLs = Set(digests).map { receiptDirectory.appending(path: "\($0).offer") }
        let receiptURL = receiptDirectory.appending(path: "\(offer.nonce.uuidString).json")
        defer {
            for offerURL in offerURLs {
                if let data = try? Data(contentsOf: offerURL),
                   let current = try? JSONDecoder().decode(Offer.self, from: data), current.nonce == offer.nonce {
                    try? FileManager.default.removeItem(at: offerURL)
                }
            }
            try? FileManager.default.removeItem(at: receiptURL)
        }
        do {
            try FileManager.default.createDirectory(
                at: receiptDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(offer)
            for offerURL in offerURLs {
                try data.write(to: offerURL, options: .atomic)
            }
        } catch {
            return false
        }
        let deadline = ContinuousClock.now + .seconds(120)
        while !Task.isCancelled, ContinuousClock.now < deadline,
              shouldContinue(), pasteboard.changeCount == changeCount {
            if let data = try? Data(contentsOf: receiptURL), data.count < 1_024,
               let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
               Self.matches(receipt, nonce: offer.nonce, offeredAt: offeredAt,
                            now: Date().timeIntervalSince1970 * 1_000) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return false
    }

    static func matches(_ receipt: Receipt, nonce: UUID, offeredAt: Double, now: Double) -> Bool {
        receipt.nonce == nonce && !receipt.attachmentID.isEmpty
            && receipt.pastedAt >= offeredAt && receipt.pastedAt <= now
    }
}
