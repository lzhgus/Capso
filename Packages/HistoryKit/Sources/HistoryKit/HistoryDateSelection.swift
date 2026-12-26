import Foundation

/// Calendar interaction uses local days. Only civil dates leave the picker.
public struct HistoryDateSelection {
    public typealias Time = HistoryFilterState.Time
    public let calendar: Calendar
    public let today: Date
    public private(set) var cursor: Date
    public private(set) var selection: Time
    private var anchor: Date?

    public init(calendar: Calendar, now: Date, selection: Time) {
        self.calendar = calendar
        today = calendar.startOfDay(for: now)
        self.selection = selection
        cursor = selection == .any ? today : min(today, selection.bounds(calendar: calendar, now: now).lowerBound)
    }

    public var month: Date { calendar.dateInterval(of: .month, for: cursor)?.start ?? cursor }

    public var weekdays: [String] {
        let names = calendar.veryShortStandaloneWeekdaySymbols
        return (0..<7).map { names[($0 + calendar.firstWeekday - 1) % 7] }
    }

    public var days: [Date?] {
        let start = month
        let blanks = (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7
        let count = calendar.range(of: .day, in: .month, for: start)?.count ?? 0
        return Array(repeating: nil, count: blanks) + (0..<count).map {
            calendar.date(byAdding: .day, value: $0, to: start).map { calendar.startOfDay(for: $0) }
        }
    }

    public mutating func move(days: Int) {
        if let date = calendar.date(byAdding: .day, value: days, to: cursor) {
            cursor = min(today, calendar.startOfDay(for: date))
        }
    }

    public mutating func turn(months: Int) {
        if let date = calendar.date(byAdding: .month, value: months, to: cursor) {
            cursor = min(today, calendar.startOfDay(for: date))
        }
    }

    /// The first click applies one day immediately. The second completes the range.
    public mutating func pick(_ date: Date) -> Bool {
        let day = calendar.startOfDay(for: date)
        guard day <= today else { return false }
        let first = anchor
        select(from: first ?? day, to: day)
        anchor = first == nil ? day : nil
        return first != nil
    }

    public mutating func select(from start: Date, to end: Date) {
        guard start <= today else { return }
        anchor = nil
        cursor = min(today, calendar.startOfDay(for: end))
        selection = .custom(.init(min(start, cursor), calendar: calendar),
                            .init(max(start, cursor), calendar: calendar))
    }

    public static func label(for time: Time, calendar: Calendar, now: Date) -> String {
        let bounds = time.bounds(calendar: calendar, now: now)
        let last = calendar.date(byAdding: .day, value: -1, to: bounds.upperBound) ?? bounds.lowerBound
        let formatter = DateIntervalFormatter()
        formatter.locale = calendar.locale ?? .current
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateTemplate = calendar.isDate(bounds.lowerBound, equalTo: now, toGranularity: .year)
            && calendar.isDate(last, equalTo: now, toGranularity: .year) ? "MMMd" : "yMMMd"
        return formatter.string(from: bounds.lowerBound, to: last)
    }
}
