import Foundation
import Testing
import SharedKit

struct CaptureRelativeTimeTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test(arguments: ["en_US", "zh_CN", "de_DE", "ja_JP"])
    func recentCapturesUseTheSystemName(identifier: String) {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: identifier)
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .abbreviated
        for offset in [-0.999, -0.001, 0, 0.3, 5] {
            let result = CaptureRelativeTime.string(for: now.addingTimeInterval(offset),
                                                    relativeTo: now, locale: formatter.locale)
            #expect(result == formatter.localizedString(fromTimeInterval: 0))
            if identifier == "en_US" { #expect(result == "now") }
        }
    }

    @Test func otherTimesKeepAbbreviatedUnits() {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        for offset in [-86_400.0, -75, -1, 6] {
            let date = now.addingTimeInterval(offset)
            #expect(CaptureRelativeTime.string(for: date, relativeTo: now) ==
                    formatter.localizedString(for: date, relativeTo: now))
        }
    }
}
