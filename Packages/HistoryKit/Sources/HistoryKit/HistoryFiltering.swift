import Foundation

public enum HistoryFiltering {
    public typealias Source = HistoryFilterState.Source
    public typealias Time = HistoryFilterState.Time
    public typealias Status = HistoryFilterState.Status

    public struct Result: Sendable {
        public fileprivate(set) var entries: [HistoryEntry] = []
        public fileprivate(set) var sources: [Source: Int] = [:]
        public fileprivate(set) var times: [Time: Int] = [:]
        public fileprivate(set) var statuses: [Status: Int] = [:]
        public fileprivate(set) var apps: [String: Int] = [:]
        public fileprivate(set) var allApps = 0
        public fileprivate(set) var agents: [String] = []
        public fileprivate(set) var appNames: [String] = []
        public fileprivate(set) var hasAnnotationHistory = false
        fileprivate var screenshots = 0
        fileprivate var recordings = 0
        fileprivate var collections = 0

        public init() {}

        public func count(for category: HistoryFilter) -> Int {
            switch category {
            case .all: screenshots + recordings
            case .screenshots: screenshots
            case .recordings: recordings
            case .collections: collections
            }
        }
    }

    /// Pass the full timeline so changing one group can update all other groups,
    /// including the category counts. PDF collections are counted independently.
    public static func apply(
        _ entries: [HistoryEntry], state: HistoryFilterState, calendar: Calendar, now: Date,
        category: HistoryFilter = .all, collectionCount: Int = 0
    ) -> Result {
        var result = Result()
        result.collections = collectionCount
        var agents: [String: Int] = [:]
        if case .agent(let name) = state.source {
            agents[name] = 0
            result.sources[state.source] = 0
        }
        var times = Time.presets
        if case .custom = state.time { times.append(state.time) }
        let ranges = times.map { $0.bounds(calendar: calendar, now: now) }
        let range = state.time.bounds(calendar: calendar, now: now)
        var timeCounts = Array(repeating: 0, count: ranges.count)
        let required = Status.options.map { state.status.union($0).rawValue }
        var statusCounts = Array(repeating: 0, count: required.count)
        let words = state.search.split(whereSeparator: \.isWhitespace).map(String.init)
        let locale = calendar.locale ?? Locale.current
        var remainingByApp: [String: [String]] = [:]

        for entry in entries {
            let recording: Bool
            switch entry.captureMode {
            case .recording, .gif: recording = true
            case .area, .fullscreen, .window: recording = false
            case .pdfPage: continue
            }
            // A recording's foreground process is not necessarily what was recorded.
            let app = recording ? nil : entry.sourceAppName
            if let app, !app.isEmpty, result.apps[app] == nil { result.apps[app] = 0 }
            if let agent = entry.agentName { agents[agent, default: 0] += 1 }
            if entry.hasAnnotations || entry.hasRedactions { result.hasAnnotationHistory = true }

            if !words.isEmpty {
                let name = app ?? ""
                let remaining: [String]
                if let cached = remainingByApp[name] {
                    remaining = cached
                } else {
                    remaining = words.filter { !contains(name, $0, locale: locale) }
                    remainingByApp[name] = remaining
                }
                if !remaining.isEmpty {
                    guard let title = entry.sourceWindowTitle,
                          remaining.allSatisfy({ contains(title, $0, locale: locale) }) else { continue }
                }
            }

            let source = entry.agentName.map(Source.agent) ?? .me
            let sourceOK = state.source == .all || state.source == source
            let timeOK = state.time == .any || range.contains(entry.createdAt)
            let appOK = state.app == nil || state.app == app
            var flags = 0
            if entry.hasAnnotations { flags |= Status.annotated.rawValue }
            if entry.hasRedactions { flags |= Status.redacted.rawValue }
            if entry.cloudURL != nil { flags |= Status.linked.rawValue }
            let statusOK = flags & state.status.rawValue == state.status.rawValue
            let matches = sourceOK && timeOK && appOK && statusOK
            if matches {
                if recording { result.recordings += 1 } else { result.screenshots += 1 }
            }
            if (category == .screenshots && recording) || (category == .recordings && !recording) { continue }
            if matches && category != .collections { result.entries.append(entry) }

            if timeOK && appOK && statusOK {
                result.sources[.all, default: 0] += 1
                result.sources[source, default: 0] += 1
            }
            if sourceOK && appOK && statusOK {
                timeCounts[0] += 1
                for i in 1..<ranges.count where ranges[i].contains(entry.createdAt) { timeCounts[i] += 1 }
            }
            if sourceOK && timeOK && statusOK {
                result.allApps += 1
                if let app, !app.isEmpty { result.apps[app, default: 0] += 1 }
            }
            if sourceOK && timeOK && appOK {
                // Count matches with the condition applied, even when it is already selected.
                for i in required.indices where flags & required[i] == required[i] { statusCounts[i] += 1 }
            }
        }
        result.times = Dictionary(uniqueKeysWithValues: zip(times, timeCounts))
        result.statuses = Dictionary(uniqueKeysWithValues: zip(Status.options, statusCounts))
        result.agents = byFrequency(agents)
        result.appNames = byFrequency(result.apps)
        return result
    }

    private static func contains(_ text: String, _ word: String, locale: Locale) -> Bool {
        text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil
    }

    private static func byFrequency(_ counts: [String: Int]) -> [String] {
        counts.keys.sorted {
            let a = counts[$0, default: 0], b = counts[$1, default: 0]
            return a == b ? $0.localizedStandardCompare($1) == .orderedAscending : a > b
        }
    }
}
