import Foundation
import Testing
@testable import HistoryKit

struct HistoryDateSelectionTests {
    private func picker(firstWeekday: Int = 1) -> HistoryDateSelection {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US")
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        calendar.firstWeekday = firstWeekday
        let now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 18, hour: 12))!
        return HistoryDateSelection(calendar: calendar, now: now, selection: .any)
    }

    @Test func oneDayAndReverseRangeAcrossDaylightSaving() throws {
        var p = picker()
        let days = p.days.compactMap { $0 }
        let one = p.pick(days[8])
        #expect(!one)
        #expect(p.selection.bounds(calendar: p.calendar, now: p.today) == days[8]..<days[9])
        let two = p.pick(days[6])
        #expect(two)
        #expect(p.selection.bounds(calendar: p.calendar, now: p.today) == days[6]..<days[9])
        let label = HistoryDateSelection.label(for: p.selection, calendar: p.calendar, now: p.today)
        #expect(label.contains("7") && label.contains("9"))
        let original = p.selection
        let future = p.pick(days[18])
        #expect(!future)
        #expect(p.selection == original)
    }

    @Test func dragAndFutureLimit() {
        var p = picker()
        let days = p.days.compactMap { $0 }
        p.select(from: days[9], to: days[1])
        #expect(p.selection.bounds(calendar: p.calendar, now: p.today) == days[1]..<days[10])
        p.select(from: days[2], to: days[21])
        #expect(p.selection.bounds(calendar: p.calendar, now: p.today) == days[2]..<days[18])
    }

    @Test func firstColumnAndHeadersFollowCalendar() {
        let sunday = picker()
        let monday = picker(firstWeekday: 2)
        #expect(sunday.weekdays.first == "S")
        #expect(monday.weekdays.first == "M")
        #expect(sunday.days[0] == sunday.month)
        #expect(monday.days.prefix(6).allSatisfy { $0 == nil })
        #expect(monday.days[6] == monday.month)
    }

    @Test func keyboardCrossesMonthsAndStopsAtToday() {
        var p = picker()
        p.move(days: 1)
        #expect(p.cursor == p.today)
        p.turn(months: -1)
        let february = p.month
        p.turn(months: 1)
        p.move(days: -17)
        let start = p.pick(p.cursor)
        #expect(!start)
        p.move(days: -7)
        p.move(days: 1)
        #expect(p.month == february)
        let finish = p.pick(p.cursor)
        #expect(finish)
        #expect(p.selection.bounds(calendar: p.calendar, now: p.today).lowerBound == p.cursor)
    }

    @Test func shortcutsOpenOnTheSelectedMonth() {
        let p = picker()
        for time in [HistoryFilterState.Time.lastWeek, .thisMonth, .lastMonth] {
            let next = HistoryDateSelection(calendar: p.calendar, now: p.today, selection: time)
            #expect(time.bounds(calendar: p.calendar, now: p.today).contains(next.cursor))
            #expect(!HistoryDateSelection.label(for: time, calendar: p.calendar, now: p.today).isEmpty)
        }
    }
}
