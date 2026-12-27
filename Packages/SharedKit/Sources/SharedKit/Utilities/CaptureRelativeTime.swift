import Foundation

public enum CaptureRelativeTime {
    public static func string(for date: Date, relativeTo now: Date = .now, locale: Locale = .current) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        // Avoid "in 0s" for new captures and tolerate slight clock skew.
        let offset = date.timeIntervalSince(now)
        if offset > -1 && offset <= 5 {
            formatter.dateTimeStyle = .named
            return formatter.localizedString(fromTimeInterval: 0)
        }
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
