import AppKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class MoreAppsCatalogTests: XCTestCase {
    private let items = MoreAppsCatalog.items

    func testItemsAreNonEmptyWithUniqueIDs() {
        XCTAssertFalse(items.isEmpty)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
    }

    func testURLsAreHTTPSWithHost() {
        for url in items.flatMap({ [$0.url, $0.chineseURL].compactMap { $0 } }) {
            XCTAssertEqual(url.scheme, "https", "\(url)")
            XCTAssertFalse((url.host() ?? "").isEmpty, "\(url)")
        }
    }

    func testResolvedURLFollowsPreferredLanguage() throws {
        for item in items {
            let chinese = item.chineseURL ?? item.url
            XCTAssertEqual(item.resolvedURL(preferredLanguages: ["zh-Hans-CN"]), chinese)
            XCTAssertEqual(item.resolvedURL(preferredLanguages: ["zh-Hant-TW", "en"]), chinese)
            XCTAssertEqual(item.resolvedURL(preferredLanguages: ["en-US"]), item.url)
            XCTAssertEqual(item.resolvedURL(preferredLanguages: ["en-US", "zh-Hans"]), item.url)
            XCTAssertEqual(item.resolvedURL(preferredLanguages: []), item.url)
        }
        let shiguang = try XCTUnwrap(items.first { $0.id == "shiguang" })
        XCTAssertEqual(
            shiguang.resolvedURL(preferredLanguages: ["zh-Hans-CN"]).absoluteString,
            "https://shiguang.lzhgus.com/zh/"
        )
        let macward = try XCTUnwrap(items.first { $0.id == "macward" })
        XCTAssertEqual(macward.resolvedURL(preferredLanguages: ["en-US"]).absoluteString, "https://macward.lzhgus.com/")
        XCTAssertEqual(macward.resolvedURL(preferredLanguages: ["zh-Hant-TW"]).absoluteString, "https://macward.lzhgus.com/zh/")
    }

    func testIconsLoadFromAppBundle() throws {
        for item in items {
            let image = try XCTUnwrap(NSImage(named: item.assetName), item.assetName)
            XCTAssertGreaterThan(image.size.width, 0)
            XCTAssertGreaterThan(image.size.height, 0)
        }
    }

    func testTextIsTranslatedAndTaglinesFitTwoLinesInEveryLanguage() throws {
        let languages = Bundle.main.localizations.filter { $0 != "Base" && $0 != "en" }
        XCTAssertEqual(languages.count, 11)
        let font = NSFont.systemFont(ofSize: 11)
        let lineHeight = ("Ag" as NSString).size(withAttributes: [.font: font]).height
        // Settings content (443) minus row padding, icon, spacing, and the button's non-text chrome.
        let widthBesideButtonTitle: CGFloat = 443 - 28 - 28 - 10 - 28 - 48

        for language in languages {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            func translated(_ key: String) -> String {
                let value = bundle.localizedString(forKey: key, value: "<missing>", table: nil)
                XCTAssertNotEqual(value, "<missing>", "\(language): \(key)")
                return value
            }
            _ = translated("More Apps")
            for item in items {
                _ = translated(item.nameKey)
                let button = translated(item.buttonTitleKey) as NSString
                let buttonWidth = button.size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
                let height = (translated(item.taglineKey) as NSString).boundingRect(
                    with: NSSize(width: widthBesideButtonTitle - buttonWidth, height: .greatestFiniteMagnitude),
                    options: .usesLineFragmentOrigin,
                    attributes: [.font: font]
                ).height
                XCTAssertLessThanOrEqual(height, lineHeight * 2 + 1, "\(language): \(item.id)")
            }
        }
    }
}
