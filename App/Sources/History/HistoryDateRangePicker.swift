import HistoryKit
import SwiftUI

struct HistoryDateRangePicker: View {
    let coordinator: HistoryCoordinator
    let close: () -> Void
    @State private var picker: HistoryDateSelection
    @FocusState private var focused: Bool
    @Environment(\.layoutDirection) private var direction
    private let occupied: Set<Date>
    private let width: CGFloat = 36
    private let height: CGFloat = 28

    init(coordinator: HistoryCoordinator, close: @escaping () -> Void) {
        self.coordinator = coordinator
        self.close = close
        occupied = Set(coordinator.allEntries.map { coordinator.calendar.startOfDay(for: $0.createdAt) })
        _picker = State(initialValue: HistoryDateSelection(
            calendar: coordinator.calendar, now: coordinator.referenceDate, selection: coordinator.filterState.time
        ))
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(picker.month, format: .dateTime.year().month(.wide))
                    .fontWeight(.semibold)
                Spacer()
                Button { picker.turn(months: -1) } label: {
                    Label("Previous Month", systemImage: "chevron.backward")
                }
                Button { picker.turn(months: 1) } label: {
                    Label("Next Month", systemImage: "chevron.forward")
                }
                .disabled(picker.calendar.isDate(picker.month, equalTo: picker.today, toGranularity: .month))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            HStack(spacing: 0) {
                let names = picker.weekdays
                ForEach(names.indices, id: \.self) { i in
                    Text(verbatim: names[i]).frame(width: width).foregroundStyle(.secondary)
                }
            }
            .accessibilityHidden(true)
            days
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack { shortcuts }.fixedSize()
                VStack { shortcuts }
            }
            .controlSize(.small)
        }
        .font(.system(size: 12).monospacedDigit())
        .frame(width: width * 7)
        .padding(14)
        .environment(\.calendar, picker.calendar)
        .environment(\.timeZone, picker.calendar.timeZone)
        .onAppear { focused = true }
        .onExitCommand(perform: close)
    }

    @ViewBuilder private var shortcuts: some View {
        shortcut("Last Week", .lastWeek)
        shortcut("This Month", .thisMonth)
        shortcut("Last Month", .lastMonth)
    }

    private func shortcut(_ label: LocalizedStringKey, _ time: HistoryFilterState.Time) -> some View {
        Button(label) {
            coordinator.filterState.time = time
            close()
        }
    }

    private func pick(_ date: Date) {
        let done = picker.pick(date)
        coordinator.filterState.time = picker.selection
        if done { close() }
    }

    private var days: some View {
        let dates = picker.days
        let range = picker.selection.bounds(calendar: picker.calendar, now: picker.today)
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(width), spacing: 0), count: 7), spacing: 0) {
            ForEach(dates.indices, id: \.self) { index in
                if let date = dates[index] {
                    cell(date, occupied: occupied.contains(date), range: range)
                } else {
                    Color.clear.frame(height: height)
                }
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard let start = day(at: value.startLocation, dates: dates),
                      let end = day(at: value.location, dates: dates), start != end else { return }
                picker.select(from: start, to: end)
            }
            .onEnded { value in
                guard let start = day(at: value.startLocation, dates: dates), start <= picker.today else { return }
                let end = day(at: value.location, dates: dates) ?? picker.cursor
                if start == end {
                    pick(start)
                } else {
                    picker.select(from: start, to: end)
                    coordinator.filterState.time = picker.selection
                    close()
                }
            })
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return]) { press in
            let forward = direction == .leftToRight ? 1 : -1
            switch press.key {
            case .return: pick(picker.cursor)
            case .upArrow: picker.move(days: -7)
            case .downArrow: picker.move(days: 7)
            case .leftArrow: picker.move(days: -forward)
            default: picker.move(days: forward)
            }
            return .handled
        }
    }

    private func day(at point: CGPoint, dates: [Date?]) -> Date? {
        guard point.x >= 0, point.x < width * 7, point.y >= 0 else { return nil }
        let col = Int(point.x / width)
        let index = Int(point.y / height) * 7 + (direction == .leftToRight ? col : 6 - col)
        return dates.indices.contains(index) ? dates[index] : nil
    }

    private func cell(_ date: Date, occupied: Bool, range: Range<Date>) -> some View {
        let future = date > picker.today
        let selected = picker.selection != .any && range.contains(date) && !future
        let end = min(picker.today, picker.calendar.date(byAdding: .day, value: -1, to: range.upperBound) ?? date)
        let endpoint = selected && (date == range.lowerBound || date == end)
        return Text(picker.calendar.component(.day, from: date), format: .number)
            .foregroundStyle(endpoint ? Color.white : .primary)
            .opacity(future ? 0.24 : occupied || selected ? 1 : 0.55)
            .frame(width: width, height: height)
            .background(selected ? Color.accentColor.opacity(0.2) : .clear)
            .background(endpoint ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if focused && picker.cursor == date {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .accessibilityRepresentation {
                Button { pick(date) } label: {
                    Text(date, format: .dateTime.year().month(.wide).day().weekday(.wide))
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(future)
            }
    }
}
