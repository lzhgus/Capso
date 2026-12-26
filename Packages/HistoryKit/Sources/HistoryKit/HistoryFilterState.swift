import Foundation

public struct HistoryFilterState: Equatable, Sendable {
    public enum Source: Hashable, Sendable {
        case all, me, agent(String)
    }

    /// A civil date follows the selected calendar's time zone, not the instant of selection.
    public struct Day: Hashable, Sendable {
        public let year: Int
        public let month: Int
        public let day: Int

        public init(year: Int, month: Int, day: Int) {
            self.year = year
            self.month = month
            self.day = day
        }

        public init(_ date: Date, calendar: Calendar) {
            self.init(year: calendar.component(.year, from: date),
                      month: calendar.component(.month, from: date),
                      day: calendar.component(.day, from: date))
        }

        public func start(in calendar: Calendar) -> Date? {
            calendar.date(from: DateComponents(year: year, month: month, day: day))
                .map { calendar.startOfDay(for: $0) }
        }
    }

    public enum Time: Hashable, Sendable {
        case any, today, yesterday, lastSevenDays, lastWeek, thisMonth, lastMonth
        case custom(Day, Day)

        public static let presets: [Self] = [.any, .today, .yesterday, .lastSevenDays, .lastWeek, .thisMonth, .lastMonth]

        public func bounds(calendar: Calendar, now: Date) -> Range<Date> {
            let today = calendar.startOfDay(for: now)
            func offset(_ unit: Calendar.Component, _ value: Int, from start: Date) -> Date {
                calendar.date(byAdding: unit, value: value, to: start)
                    .map { calendar.startOfDay(for: $0) } ?? start
            }
            switch self {
            case .any:
                return Date.distantPast..<Date.distantFuture
            case .today:
                return today..<offset(.day, 1, from: today)
            case .yesterday:
                return offset(.day, -1, from: today)..<today
            case .lastSevenDays:
                return offset(.day, -6, from: today)..<offset(.day, 1, from: today)
            case .lastWeek, .thisMonth, .lastMonth:
                let unit: Calendar.Component = self == .lastWeek ? .weekOfYear : .month
                guard let interval = calendar.dateInterval(of: unit, for: now) else { return today..<today }
                if self == .thisMonth { return interval.start..<interval.end }
                return offset(unit, -1, from: interval.start)..<interval.start
            case .custom(let first, let last):
                guard let a = first.start(in: calendar), let b = last.start(in: calendar) else { return today..<today }
                return min(a, b)..<offset(.day, 1, from: max(a, b))
            }
        }
    }

    public struct Status: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let annotated = Self(rawValue: 1)
        public static let redacted = Self(rawValue: 2)
        public static let linked = Self(rawValue: 4)
        public static let options: [Self] = [.annotated, .redacted, .linked]
    }

    public var source: Source = .all
    public var time: Time = .any
    public var status: Status = []
    public var app: String?
    public var search = ""

    public init() {}

    public var isActive: Bool {
        source != .all || time != .any || !status.isEmpty || app != nil || search.contains { !$0.isWhitespace }
    }

    public var requiresAnnotationHistory: Bool {
        !status.isDisjoint(with: [.annotated, .redacted])
    }
}
