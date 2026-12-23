import AnnotationKit
import AppKit
import CaptureKit
import MotionKit
import XCTest
@testable import Capso

final class CaptureLocalizationTests: XCTestCase {
    func testCaptureStringsShipInEverySupportedLanguage() throws {
        try checkTranslations(in: "Localizable", including: [
            "Review & Copy", "Review and edit the text, then click Copy.",
            "Show links from text and QR codes below the editor",
            "OCR — Text Recognition", "TRANSLATION", "Red", "Hollow", "Capture failed: %@",
            "OCR retry process exited with status %@.", "The translation service reported an error.",
            "Connection failed: %@", "API key saved"
        ])
    }

    func testCaptureErrorsKeepWindowIDsAndOriginalDetails() {
        let windowID = "123456"
        XCTAssertEqual(CaptureError.windowNotFound(123456).localizedDescription,
                       String(localized: "Window with ID \(windowID) not found."))
        let reason = "Error 100% %@"
        XCTAssertEqual(CaptureError.captureFailed(reason).localizedDescription,
                       String(localized: "Capture failed: \(reason)"))
    }

    func testRecordingEditorStringsShipInEverySupportedLanguage() throws {
        try checkTranslations(in: "RecordingEditor", including: [
            "Frame", "Audio", "Motion", "%lld markers", "%.2fs", "%.1fs", "%lldms", "This recording has no audio track.",
            "The SRT file contains no valid subtitles.", "Duplicate template parameter: %@"
        ])
    }

    func testBuiltInMotionControlsHaveLocalizedLabelsAndChoices() throws {
        let parameters = BuiltInMotionTemplates.all.flatMap(\.schema)
        XCTAssertFalse(parameters.isEmpty)
        let labels = parameters.map(\.label) + parameters.flatMap { ($0.options ?? []).map(\.capitalized) }
        for language in Bundle.main.localizations where language != "Base" && language != "en" {
            let folder = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("\(language).lproj")
            let bundle = try XCTUnwrap(Bundle(url: folder))
            for label in Set(labels) {
                let shared = bundle.localizedString(forKey: label, value: "MISSING", table: nil)
                let result = bundle.localizedString(forKey: label, value: shared, table: "RecordingEditor")
                XCTAssertNotEqual(result, "MISSING", "\(language) lacks \(label)")
            }
        }
    }

    func testAnnotationColorsPreserveCustomHexAndDistinguishThePresets() throws {
        let custom = try XCTUnwrap(AnnotationColor(rawValue: "#12AB34"))
        XCTAssertEqual(custom.localizedDisplayName, "#12AB34")
        XCTAssertEqual(Set(AnnotationColor.allCases.map(\.localizedDisplayName)).count, AnnotationColor.allCases.count)
    }

    func testOCRCountsChooseTheirPluralFormsIndependently() throws {
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        let english = try XCTUnwrap(Bundle(url: resources.appendingPathComponent("en.lproj")))
        let locale = Locale(identifier: "en")
        func summary(_ regions: Int, _ chars: Int) -> String {
            String(localized: "\(regions) regions · \(chars) chars", bundle: english, locale: locale)
        }
        XCTAssertEqual(summary(1, 7), "1 region · 7 chars")
        XCTAssertEqual(summary(2, 1), "2 regions · 1 char")
        XCTAssertEqual(summary(0, 0), "0 regions · 0 chars")
        let one = 1
        let two = 2
        XCTAssertEqual(String(localized: "Copied \(one) characters", bundle: english, locale: locale), "Copied 1 character")
        XCTAssertEqual(String(localized: "Copied \(two) characters", bundle: english, locale: locale), "Copied 2 characters")
    }

    @MainActor
    func testLongRecognitionToastFitsTheVisibleScreen() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let short = ToastWindow(message: "Saved", screen: screen)
        let long = ToastWindow(message: String(repeating: "Texterkennung fehlgeschlagen. ", count: 50), screen: screen)
        defer {
            short.orderOut(nil)
            long.orderOut(nil)
        }
        let shortSize = short.frame.size
        let longSize = long.frame.size
        short.show()
        long.show()
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))
        XCTAssertEqual(short.frame.size, shortSize)
        XCTAssertEqual(long.frame.size, longSize)
        XCTAssertTrue(screen.visibleFrame.contains(long.frame))
        XCTAssertGreaterThan(long.frame.height, short.frame.height)
        XCTAssertLessThan(short.frame.width, long.frame.width)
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
