import Foundation
import XCTest
@testable import Capso

@MainActor
final class InterfaceLanguageTests: XCTestCase {
    private let domain = "InterfaceLanguageTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: domain)!

    private func makeLanguage(_ global: [String], launch: String = "en") -> InterfaceLanguage {
        addTeardownBlock { [domain] in
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        }
        let language = InterfaceLanguage(
            defaults: defaults, domain: domain, globalLanguages: { global }, launchLanguage: launch
        )
        language.refresh()
        return language
    }

    private var stored: [String]? {
        defaults.persistentDomain(forName: domain)?["AppleLanguages"] as? [String]
    }

    func testGlobalLanguagesDoNotImplyAnAppOverride() {
        let language = makeLanguage(["fr-CA", "en-US"], launch: "fr")
        XCTAssertNil(stored)
        XCTAssertNil(language.selection)
        XCTAssertFalse(language.requiresRelaunch)
    }

    func testSelectionPreservesGlobalOrderAndVariantsWithoutDuplicates() {
        let language = makeLanguage(["en-US", "fr-CA", "nl-NL", "en-US", "fr-CA"])
        language.select("fr")
        XCTAssertEqual(stored, ["fr-CA", "en-US", "nl-NL"])
        XCTAssertEqual(language.selection, "fr")
        language.select("ja")
        XCTAssertEqual(stored, ["ja", "en-US", "fr-CA", "nl-NL"])
    }

    func testChineseScriptsStayDistinct() {
        let language = makeLanguage(["zh-Hant-TW", "en-US", "zh-Hans-US"])
        language.select("zh-Hans")
        XCTAssertEqual(stored, ["zh-Hans-US", "zh-Hant-TW", "en-US"])
        XCTAssertEqual(language.selection, "zh-Hans")
        language.select("zh-Hant")
        XCTAssertEqual(stored, ["zh-Hant-TW", "en-US", "zh-Hans-US"])
        XCTAssertEqual(language.selection, "zh-Hant")
    }

    func testEuropeanPortugueseDoesNotReplaceBrazilianPortuguese() {
        let language = makeLanguage(["pt-PT", "en-US"])
        language.select("pt-BR")
        XCTAssertEqual(stored, ["pt-BR", "pt-PT", "en-US"])
    }

    func testRefreshReadsExternalOverrideAndSystemDefaultRemovesIt() {
        let language = makeLanguage(["en-US"])
        defaults.set(["fr-CA"], forKey: "AppleLanguages")
        language.refresh()
        XCTAssertEqual(language.selection, "fr")
        XCTAssertTrue(language.requiresRelaunch)
        language.select(nil)
        XCTAssertNil(defaults.persistentDomain(forName: domain)?["AppleLanguages"])
        XCTAssertNil(language.selection)
        XCTAssertFalse(language.requiresRelaunch)
    }

    func testRelaunchComparesResolvedLanguageWithLaunchLanguage() {
        let language = makeLanguage(["nl-NL", "fr-CA"])
        XCTAssertTrue(language.requiresRelaunch)
        language.select("en")
        XCTAssertFalse(language.requiresRelaunch)
        language.select("fr")
        XCTAssertTrue(language.requiresRelaunch)
        language.select("en")
        XCTAssertFalse(language.requiresRelaunch)
        language.select(nil)
        XCTAssertTrue(language.requiresRelaunch)
    }

    func testInterfaceLanguageTranslations() throws {
        let codes = ["de", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "tr", "zh-Hans", "zh-Hant"]
        XCTAssertEqual(InterfaceLanguage.options.map(\.code), ["en"] + codes)
        for code in codes {
            let url = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("\(code).lproj/Localizable.strings")
            let strings = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
            for key in ["Language", "Interface Language", "System Default"] {
                let value = try XCTUnwrap(strings[key], "\(code): \(key)")
                XCTAssertFalse(value.isEmpty)
                XCTAssertNotEqual(value, key, code)
            }
        }
    }
}
