import HistoryKit
import SwiftUI

@MainActor
@Observable
final class HistorySidebarVisibility {
    private let defaults: UserDefaults
    private static let key = "historySidebarCollapsed"
    private(set) var collapsed: Bool
    var overlay = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
        collapsed = defaults.bool(forKey: Self.key)
    }

    func inline(at width: CGFloat) -> Bool { width >= 640 && !collapsed }

    func toggle(at width: CGFloat) {
        if width < 640 {
            overlay.toggle()
        } else {
            overlay = false
            collapsed.toggle()
            defaults.set(collapsed, forKey: Self.key)
        }
    }
}

/// The rows currently offered by the sidebar. Chips and the empty state share their labels.
enum HistorySidebarFilter: Hashable {
    case source(HistoryFilterState.Source)
    case time(HistoryFilterState.Time)
    case app(String), search(String)
    case dates
    case status(HistoryFilterState.Status)

    static let times: [Self] = [.time(.any), .time(.today), .time(.yesterday), .time(.lastSevenDays), .dates]

    @MainActor
    func title(in coordinator: HistoryCoordinator) -> String {
        switch self {
        case .app(let text), .search(let text): text
        case .source(.all): String(localized: "All")
        case .source(.me): String(localized: "My Captures")
        case .source(.agent(let name)): name
        case .time(.today): String(localized: "Today")
        case .time(.yesterday): String(localized: "Yesterday")
        case .time(.lastSevenDays): String(localized: "Last 7 Days")
        case .time(.any): String(localized: "Any Time")
        case .dates where !selected(in: coordinator.filterState): String(localized: "Choose Dates…")
        case .dates, .time:
            HistoryDateSelection.label(for: coordinator.filterState.time, calendar: coordinator.calendar,
                                       now: coordinator.referenceDate)
        case .status(.annotated): String(localized: "Has Annotations")
        case .status(.redacted): String(localized: "Has Redactions")
        case .status: String(localized: "Has Link")
        }
    }

    func count(in result: HistoryFiltering.Result) -> Int {
        switch self {
        case .source(let source): result.sources[source, default: 0]
        case .dates, .app, .search: result.entries.count
        case .time(let time): result.times[time, default: 0]
        case .status(let status): result.statuses[status, default: 0]
        }
    }

    func selected(in state: HistoryFilterState) -> Bool {
        switch self {
        case .source(let source): state.source == source
        case .time(let time): state.time == time
        case .app(let app): state.app == app
        case .search(let text): state.search == text
        case .dates: !Self.times.contains(.time(state.time))
        case .status(let status): state.status.contains(status)
        }
    }

    func select(in state: inout HistoryFilterState) {
        switch self {
        case .source(let source): state.source = source
        case .app(let app): state.app = app
        case .search(let text): state.search = text
        case .dates: break
        case .time(let time): state.time = time
        case .status(let status): state.status.formSymmetricDifference(status)
        }
    }

    func remove(from state: inout HistoryFilterState) {
        switch self {
        case .source: state.source = .all
        case .app: state.app = nil
        case .search: state.search = ""
        case .time, .dates: state.time = .any
        case .status(let status): state.status.remove(status)
        }
    }

    static func active(in state: HistoryFilterState) -> [Self] {
        var rows: [Self] = []
        if state.source != .all { rows.append(.source(state.source)) }
        if state.time != .any { rows.append(.time(state.time)) }
        for status in HistoryFilterState.Status.options where state.status.contains(status) {
            rows.append(.status(status))
        }
        if let app = state.app { rows.append(.app(app)) }
        if state.search.contains(where: { !$0.isWhitespace }) { rows.append(.search(state.search)) }
        return rows
    }
}

extension HistoryCoordinator {
    func showsFilterChips(at width: CGFloat) -> Bool {
        currentFilter != .collections && filterState.isActive && !sidebar.inline(at: width)
    }

    var sidebarSources: [HistorySidebarFilter] {
        guard !filtered.agents.isEmpty || filterState.source != .all else { return [] }
        return [.source(.all), .source(.me)] + filtered.agents.map { .source(.agent($0)) }
    }

    var sidebarStatuses: [HistorySidebarFilter] {
        showsAnnotationFilters ? HistoryFilterState.Status.options.map(HistorySidebarFilter.status) : [.status(.linked)]
    }
}

struct HistorySidebarView: View {
    typealias Row = HistorySidebarFilter

    let coordinator: HistoryCoordinator
    @FocusState private var focused: Bool
    @State private var cursor: Row?
    @State private var showDates = false

    private var rows: [Row] { coordinator.sidebarSources + Row.times + coordinator.sidebarStatuses }

    private var width: CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]
        let longest = rows.map { ($0.title(in: coordinator) as NSString).size(withAttributes: attributes).width }.max() ?? 0
        return min(220, max(168, ceil(longest) + 82))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !coordinator.sidebarSources.isEmpty {
                        group("Source", coordinator.sidebarSources)
                    }
                    group("Time", Row.times)
                    group("Status", coordinator.sidebarStatuses)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 14)
            }
            .frame(width: width)
            .background(.quaternary.opacity(0.32))
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onChange(of: focused) { _, active in
                if active, cursor == nil { cursor = rows.first }
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .return, .space]) { press in
                // The popover shares the sidebar's key responder chain.
                guard !showDates else { return .ignored }
                let options = rows
                let index = cursor.flatMap { options.firstIndex(of: $0) } ?? 0
                if press.key == .return || press.key == .space {
                    activate(options[index])
                } else {
                    let next = min(max(0, index + (press.key == .upArrow ? -1 : 1)), options.count - 1)
                    cursor = options[next]
                    proxy.scrollTo(options[next])
                }
                return .handled
            }
        }
    }

    private func activate(_ row: Row) {
        if row == .dates {
            showDates = true
        } else {
            row.select(in: &coordinator.filterState)
        }
        cursor = row
        focused = true
    }

    private func group(_ title: LocalizedStringKey, _ options: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 3)
                .accessibilityAddTraits(.isHeader)
            ForEach(options, id: \.self) { row in
                if row == .dates {
                    filterButton(row).id(row)
                        .popover(isPresented: $showDates, arrowEdge: .trailing) {
                            HistoryDateRangePicker(coordinator: coordinator) { showDates = false }
                                .id(coordinator.calendar)
                                .id(coordinator.calendar.startOfDay(for: coordinator.referenceDate))
                        }
                } else {
                    filterButton(row).id(row)
                }
            }
        }
    }

    private func filterButton(_ row: Row) -> some View {
        let selected = row.selected(in: coordinator.filterState)
        let count = row.count(in: coordinator.filtered)
        let toggle = if case .status = row { true } else { false }
        let highlighted = selected && !toggle
        let title = row.title(in: coordinator)
        let showsCount = row != .dates || selected
        let label = showsCount ? String(localized: "\(title), \(count) items") : title
        return Button {
            activate(row)
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: title)
                    .truncationMode(.middle)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if showsCount {
                    Text(count.formatted())
                        .font(.system(size: 11).monospacedDigit())
                        .fixedSize()
                        .opacity(highlighted ? 1 : 0.75)
                }
                if toggle && selected {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                }
            }
            .font(.system(size: 12, weight: highlighted ? .medium : .regular))
            .foregroundStyle(highlighted ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(highlighted ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if focused && cursor == row {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2).padding(-2)
                }
            }
            .contentShape(Rectangle())
            .opacity(showsCount && count == 0 ? 0.58 : 1)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(title)
        .accessibilityRepresentation {
            if toggle {
                Toggle(label, isOn: Binding(get: { selected }, set: { _ in activate(row) })).toggleStyle(.switch)
            } else {
                Button(label) { activate(row) }
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}
