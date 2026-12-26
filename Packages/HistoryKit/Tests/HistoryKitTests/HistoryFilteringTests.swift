import Foundation
import Testing
@testable import HistoryKit

struct HistoryFilteringTests {
    typealias State = HistoryFilterState
    typealias Day = State.Day
    typealias Time = State.Time

    private func calendar(_ zone: String = "America/Los_Angeles", first: Int = 2) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: zone)!
        cal.firstWeekday = first
        return cal
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ hour: Int = 0) -> Date {
        calendar().date(from: DateComponents(year: y, month: m, day: d, hour: hour))!
    }

    @Test func calendarBoundaries() {
        let cal = calendar()
        let cases: [(Time, Date, Date, Date)] = [
            (.today, date(2026, 6, 15, 14), date(2026, 6, 15), date(2026, 6, 16)),
            (.yesterday, date(2026, 1, 1), date(2025, 12, 31), date(2026, 1, 1)),
            (.yesterday, date(2024, 3, 1), date(2024, 2, 29), date(2024, 3, 1)),
            (.lastSevenDays, date(2026, 1, 1), date(2025, 12, 26), date(2026, 1, 2)),
            (.lastWeek, date(2026, 1, 1), date(2025, 12, 22), date(2025, 12, 29)),
            (.lastWeek, date(2026, 3, 9), date(2026, 3, 2), date(2026, 3, 9)),
            (.thisMonth, date(2026, 12, 1), date(2026, 12, 1), date(2027, 1, 1)),
            (.lastMonth, date(2026, 1, 1), date(2025, 12, 1), date(2026, 1, 1)),
            (.lastMonth, date(2024, 3, 1), date(2024, 2, 1), date(2024, 3, 1)),
            (.today, date(2026, 3, 8, 11), date(2026, 3, 8), date(2026, 3, 9)),
            (.today, date(2026, 11, 1, 11), date(2026, 11, 1), date(2026, 11, 2))
        ]
        for (time, now, start, end) in cases {
            let interval = time.bounds(calendar: cal, now: now)
            #expect(interval == start..<end)
            #expect(interval.contains(start) && !interval.contains(end))
            var state = State()
            state.time = time
            let entries = [start.addingTimeInterval(-1), start, end.addingTimeInterval(-1), end].map { row($0) }
            let result = HistoryFiltering.apply(entries, state: state, calendar: cal, now: now)
            #expect(result.entries.map(\.id) == [entries[1].id, entries[2].id])
        }
        let sunday = Time.lastWeek.bounds(calendar: calendar(first: 1), now: date(2026, 1, 1))
        #expect(sunday == date(2025, 12, 21)..<date(2025, 12, 28))
    }

    @Test func sevenCivilDaysAcrossBothClockChanges() {
        for month in [3, 11] {
            let now = date(2026, month, month == 3 ? 10 : 3, 15)
            let cal = calendar()
            let interval = Time.lastSevenDays.bounds(calendar: cal, now: now)
            #expect(cal.dateComponents([.day], from: interval.lowerBound, to: interval.upperBound).day == 7)
            for offset in -7...1 {
                let day = cal.date(byAdding: .day, value: offset, to: now)!
                #expect(interval.contains(day) == (-6...0).contains(offset))
            }
        }
    }

    @Test func customDaysFollowTimeZoneAndIncludeBothEnds() {
        let first = Day(year: 2026, month: 3, day: 8)
        let last = Day(year: 2026, month: 3, day: 10)
        let now = date(2026, 4, 1)
        let local = Time.custom(last, first).bounds(calendar: calendar(), now: now)
        #expect(local == date(2026, 3, 8)..<date(2026, 3, 11))
        let tokyo = calendar("Asia/Tokyo")
        let moved = Time.custom(first, last).bounds(calendar: tokyo, now: now)
        #expect(moved != local)
        #expect(Day(moved.lowerBound, calendar: tokyo) == first)
        #expect(Day(moved.upperBound, calendar: tokyo) == Day(year: 2026, month: 3, day: 11))
        let same = Time.custom(first, first).bounds(calendar: calendar(), now: now)
        #expect(same == date(2026, 3, 8)..<date(2026, 3, 9))
    }

    private func row(
        _ date: Date, _ mode: HistoryCaptureMode = .area, agent: String? = nil,
        app: String? = nil, title: String? = nil, flags: State.Status = []
    ) -> HistoryEntry {
        var item = HistoryEntry(
            createdAt: date, captureMode: mode, imageWidth: 10, imageHeight: 10,
            sourceAppName: app, sourceWindowTitle: title, thumbnailFileName: "thumb",
            fullImageFileName: "file", fileSize: 1,
            cloudURL: flags.contains(.linked) ? "https://example.invalid" : nil, agentName: agent
        )
        item.hasAnnotations = flags.contains(.annotated)
        item.hasRedactions = flags.contains(.redacted)
        return item
    }

    @Test func searchAndAppSelection() {
        let now = date(2026, 7, 1)
        let rows = [
            row(now, app: "Café", title: "Résumé 東京 한국어 中文"),
            row(now, app: "Cafe"), row(now, .recording, app: "Cafe"), row(now, .gif, app: "Cafe"),
            row(now, .pdfPage, app: "Cafe")
        ]
        var state = State()
        for term in ["  CAFE  RESUME  ", "résumé", "東京 中文", "한국어", "中文", "café 東京"] {
            state.search = term
            let result = HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now)
            #expect(result.entries.map(\.id) == [rows[0].id])
        }
        state.search = "cafe"
        #expect(HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now).entries.count == 2)
        state.search = " "
        #expect(!state.isActive)
        state.app = "Cafe"
        let result = HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now)
        #expect(result.entries.map(\.id) == [rows[1].id])
        #expect(result.allApps == 4)
    }

    @Test func appMenuFollowsOtherFiltersAndOmitsRecordingMetadata() {
        let now = date(2026, 4, 1)
        let rows = [row(now, app: "Atlas"), row(now, app: "Atlas"), row(now, app: "Board", flags: .linked),
                    row(now, .recording, app: "Board", flags: .linked), row(now, .gif, app: "Hidden")]
        var state = State()
        let all = HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now)
        #expect(all.appNames == ["Atlas", "Board"])
        #expect(all.apps == ["Atlas": 2, "Board": 1])
        state.status = .linked
        state.app = "Board"
        let result = HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now)
        #expect(result.appNames == ["Board", "Atlas"])
        #expect(result.apps == ["Board": 1, "Atlas": 0])
        #expect(result.allApps == 2)
        #expect(result.entries == [rows[2]])
    }

    @Test func everyPairOfFiltersIntersects() {
        let now = date(2026, 4, 1)
        let rows = (0..<32).map { i in
            row(i & 1 == 0 ? now : date(2026, 3, 31), agent: i & 2 == 0 ? "Alpha" : nil,
                app: i & 4 == 0 ? "Canvas" : "Notes", title: i & 8 == 0 ? "Draft" : nil,
                flags: i & 16 == 0 ? [.linked, .redacted] : [.redacted])
        }
        let filters: [(inout State) -> Void] = [
            { $0.time = .today }, { $0.source = .agent("Alpha") }, { $0.app = "Canvas" },
            { $0.search = "draft" }, { $0.status = [.linked, .redacted] }
        ]
        for i in filters.indices {
            for j in filters.indices where j > i {
                var state = State()
                filters[i](&state)
                filters[j](&state)
                let expected = rows.indices.filter { $0 & (1 << i | 1 << j) == 0 }.map { rows[$0].id }
                let result = HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now)
                #expect(result.entries.map(\.id) == expected)
            }
        }
    }

    @Test func selectedAgentSurvivesDeletionOfItsLastCapture() {
        let now = date(2026, 2, 3)
        var state = State()
        state.source = .agent("Atlas")
        for rows in [[], [row(now)], [row(now, agent: "Orbit")]] {
            let result = HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now)
            #expect(result.entries.isEmpty)
            #expect(result.agents.last == "Atlas")
            #expect(result.sources[state.source] == 0)
        }
        let restored = HistoryFiltering.apply([row(now, agent: "Atlas")], state: state, calendar: calendar(), now: now)
        #expect(restored.agents == ["Atlas"])
        #expect(restored.sources[state.source] == 1)
        state.source = .all
        #expect(HistoryFiltering.apply([], state: state, calendar: calendar(), now: now).agents.isEmpty)
    }

    @Test func selectedStatusesCountTheIntersection() {
        let now = date(2026, 2, 3)
        let rows = [row(now, flags: .linked), row(now, flags: .redacted)]
        var state = State()
        state.status = [.linked, .redacted]
        let result = HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now)
        #expect(result.entries.isEmpty)
        #expect(result.statuses[.linked] == 0)
        #expect(result.statuses[.redacted] == 0)
    }

    @Test func everyCounterReflectsTheAppliedCondition() {
        let now = date(2026, 2, 3)
        var rows: [HistoryEntry] = []
        for i in 0..<120 {
            rows.append(row(date(2026, 2, i % 3 + 1), i % 5 == 0 ? .gif : .window,
                            agent: i % 7 == 0 ? "Beta" : i % 2 == 0 ? "Alpha" : nil,
                            app: i % 4 == 0 ? "Notes" : "Canvas", title: i % 6 == 0 ? nil : "Draft",
                            flags: State.Status(rawValue: i % 8)))
        }
        let day = Day(now, calendar: calendar())
        let categories: [HistoryFilter] = [.all, .recordings, .screenshots]
        for category in categories {
            for mask in 0...7 {
                var state = State()
                state.source = .agent("Alpha")
                state.time = .custom(day, day)
                state.status = .init(rawValue: mask)
                state.app = "Canvas"
                state.search = "draft"
                let result = HistoryFiltering.apply(rows, state: state, calendar: calendar(), now: now,
                                                    category: category, collectionCount: 3)
                func count(_ filter: HistoryFilter, _ change: (inout State) -> Void) -> Int {
                    var next = state
                    change(&next)
                    return HistoryFiltering.apply(rows, state: next, calendar: calendar(), now: now, category: filter).entries.count
                }
                #expect(result.agents == ["Alpha", "Beta"])
                #expect(Set(result.appNames) == ["Canvas", "Notes"])
                let counts = result.appNames.map { result.apps[$0, default: 0] }
                #expect(counts == counts.sorted(by: >))
                #expect(result.count(for: .collections) == 3)
                for tab in categories { #expect(result.count(for: tab) == count(tab) { _ in }) }
                for source in [State.Source.all, .me, .agent("Alpha"), .agent("Beta")] {
                    #expect(result.sources[source, default: 0] == count(category) { $0.source = source })
                }
                for time in Time.presets + [.custom(day, day)] {
                    #expect(result.times[time] == count(category) { $0.time = time })
                }
                for flag in State.Status.options {
                    #expect(result.statuses[flag] == count(category) { $0.status.insert(flag) })
                }
                for app in result.appNames {
                    #expect(result.apps[app, default: 0] == count(category) { $0.app = app })
                }
                #expect(result.allApps == count(category) { $0.app = nil })
            }
        }
    }

    @Test func filteringBudget() {
        let now = date(2026, 8, 1)
        let cal = calendar()
        var state = State()
        state.time = .lastSevenDays
        state.search = "canvas"
        for n in [5_000, 20_000] {
            let rows = (0..<n).map { i in
                row(now, agent: i.isMultiple(of: 2) ? "Alpha" : nil, app: "Canvas \(i % 10)", flags: [.annotated, .linked])
            }
            var samples: [Duration] = []
            for _ in 0..<5 {
                let start = ContinuousClock.now
                let result = HistoryFiltering.apply(rows, state: state, calendar: cal, now: now)
                samples.append(start.duration(to: .now))
                #expect(result.entries.count == n)
            }
            let median = samples.sorted()[2]
            print("Filtering \(n) entries (median): \(median)")
            #if DEBUG
            #expect(median < .milliseconds(n / 250))
            #else
            #expect(median < .milliseconds(n / 500))
            #endif
        }
    }
}
