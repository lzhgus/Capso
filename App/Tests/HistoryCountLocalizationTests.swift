import Foundation
import XCTest

final class HistoryCountLocalizationTests: XCTestCase {
    private func localization(_ language: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
        return try XCTUnwrap(Bundle(path: path))
    }

    func testResultCountAndAccessibilityUseTheMatchedCount() throws {
        let cases = [
            ("en", 0, "0 items", "Found 0 items", "9 total"),
            ("en", 1, "1 item", "Found 1 item", "9 total"),
            ("en", 2, "2 items", "Found 2 items", "9 total"),
            ("ru", 0, "0 объектов", "Найдено 0 объектов", "Всего 9"),
            ("ru", 1, "1 объект", "Найден 1 объект", "Всего 9"),
            ("ru", 2, "2 объекта", "Найдено 2 объекта", "Всего 9"),
            ("ru", 5, "5 объектов", "Найдено 5 объектов", "Всего 9")
        ]
        let title = "Atlas"
        let total = 9
        for (language, count, items, found, overall) in cases {
            let bundle = try localization(language)
            let locale = Locale(identifier: language)
            XCTAssertEqual(String(localized: "\(count) items", bundle: bundle, locale: locale), items)
            XCTAssertEqual(String(localized: "\(title), \(count) items", bundle: bundle, locale: locale),
                           "\(title), \(items)")
            XCTAssertEqual(String(localized: "Found \(count) items", bundle: bundle, locale: locale), found)
            XCTAssertEqual(String(localized: "Found \(count) items · \(total) total", bundle: bundle, locale: locale),
                           "\(found) · \(overall)")
        }
    }

    func testClearConfirmationUsesEachQuantityIndependently() throws {
        let cases = [
            ("en", 0, 1, 2, "0 screenshots · 1 recording · 2 PDF collections"),
            ("en", 1, 2, 1, "1 screenshot · 2 recordings · 1 PDF collection"),
            ("ru", 1, 2, 5, "1 снимок экрана · 2 записи · 5 коллекций PDF"),
            ("ru", 22, 11, 21, "22 снимка экрана · 11 записей · 21 коллекция PDF")
        ]
        for (language, shots, videos, collections, expected) in cases {
            let bundle = try localization(language)
            let message = String(
                localized: "Screenshots: \(shots) · Recordings: \(videos) · PDF collections: \(collections)",
                bundle: bundle, locale: Locale(identifier: language)
            )
            XCTAssertEqual(message, expected)
        }
    }
}
