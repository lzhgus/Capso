// Packages/ShareKit/Tests/ShareKitTests/ShareConfigTests.swift

import Testing
import Foundation
@testable import ShareKit

@Suite("ShareConfig")
struct ShareConfigTests {
    @Test("publicURL preserves extension and strips trailing slash from prefix")
    func publicURLNormalization() {
        let withSlash = ShareConfig(provider: .r2, urlPrefix: "https://share.example.com/", bucket: "capso", fields: ["accountID": "acct"])
        #expect(withSlash.publicURL(forObjectKey: "abc1234.png").absoluteString == "https://share.example.com/abc1234.png")

        let withoutSlash = ShareConfig(provider: .r2, urlPrefix: "https://share.example.com", bucket: "capso", fields: ["accountID": "acct"])
        #expect(withoutSlash.publicURL(forObjectKey: "xyz5678.mp4").absoluteString == "https://share.example.com/xyz5678.mp4")
    }

    @Test("normalizePrefix strips trailing slash")
    func normalize() {
        #expect(ShareConfig.normalizePrefix("https://x.com/") == "https://x.com")
        #expect(ShareConfig.normalizePrefix("https://x.com") == "https://x.com")
    }

    @Test("validatePrefix rejects invalid prefixes", arguments: [
        "http://x.com",
        "https://",
        "https:///",
        "https://x.com?foo=bar",
        "https://x.com#frag",
    ])
    func rejectsInvalidPrefix(prefix: String) {
        #expect(throws: ShareError.self) {
            try ShareConfig.validatePrefix(prefix)
        }
    }

    @Test("validatePrefix accepts https")
    func acceptsHTTPS() throws {
        try ShareConfig.validatePrefix("https://share.example.com")
    }

    @Test("normalizePrefix strips multiple trailing slashes")
    func normalizeMultipleSlashes() {
        #expect(ShareConfig.normalizePrefix("https://x.com//") == "https://x.com")
        #expect(ShareConfig.normalizePrefix("https://x.com///") == "https://x.com")
    }
}
