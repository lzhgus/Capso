import AnnotationKit
import Foundation
import XCTest
@testable import Capso

final class CaptureLocalizationTests: XCTestCase {
    func testCaptureStringsShipInEverySupportedLanguage() throws {
        try checkTranslations(in: "Localizable", including: ["OCR — Text Recognition", "TRANSLATION", "Red", "Hollow"])
    }

    func testAnnotationColorsPreserveCustomHexAndDistinguishThePresets() throws {
        let custom = try XCTUnwrap(AnnotationColor(rawValue: "#12AB34"))
        XCTAssertEqual(custom.localizedDisplayName, "#12AB34")
        XCTAssertEqual(Set(AnnotationColor.allCases.map(\.localizedDisplayName)).count, AnnotationColor.allCases.count)
    }

    func testOCRCountsChooseTheirPluralFormsIndependently() throws {
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        let english = try XCTUnwrap(Bundle(url: resources.appendingPathComponent("en.lproj")))
        func summary(_ regions: Int, _ chars: Int) -> String {
            String(localized: "\(regions) regions · \(chars) chars", bundle: english, locale: Locale(identifier: "en"))
        }
        XCTAssertEqual(summary(1, 7), "1 region · 7 chars")
        XCTAssertEqual(summary(2, 1), "2 regions · 1 char")
        XCTAssertEqual(summary(0, 0), "0 regions · 0 chars")
    }

    private func checkTranslations(in table: String, including required: Set<String>) throws {
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        let languages = Bundle.main.localizations.filter { $0 != "en" && $0 != "Base" }
        XCTAssertFalse(languages.isEmpty)
        var keysByLanguage = [String: Set<String>]()
        for language in languages {
            // Read the shipped tables directly so a fallback language cannot hide missing translations.
            let folder = resources.appendingPathComponent("\(language).lproj")
            var keys = Set<String>()
            for suffix in ["strings", "stringsdict"] {
                let file = folder.appendingPathComponent("\(table).\(suffix)")
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
                keys.formUnion(try XCTUnwrap(plist as? [String: Any]).keys)
            }
            keysByLanguage[language] = keys
        }
        let expected = keysByLanguage.values.reduce(required) { $0.union($1) }
        for (language, keys) in keysByLanguage {
            let missing = expected.subtracting(keys)
            XCTAssertTrue(missing.isEmpty, "\(table) in \(language) lacks \(missing.count) keys, including \(missing.sorted().prefix(5))")
        }
    }
}
