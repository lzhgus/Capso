import HistoryKit
import SwiftUI

struct HistoryFilterChips: View {
    let coordinator: HistoryCoordinator

    var body: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(HistorySidebarFilter.active(in: coordinator.filterState), id: \.self) { row in
                        Button {
                            row.remove(from: &coordinator.filterState)
                        } label: {
                            HStack(spacing: 5) {
                                Text(verbatim: row.title(in: coordinator))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 180)
                                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.13), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(row.title(in: coordinator))
                        .accessibilityLabel(String(localized: "\(row.title(in: coordinator)), remove filter"))
                    }
                }
            }
            Button("Clear Filters") { coordinator.filterState = HistoryFilterState() }
                .buttonStyle(.link)
                .fixedSize()
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct HistoryAnnotationNote: View {
    var body: some View {
        Text("Only screenshots edited after AI agent access was enabled appear here.")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct HistoryNoMatchesView: View {
    let coordinator: HistoryCoordinator

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text("No matching captures")
                .font(.system(size: 14, weight: .semibold))
            let labels = HistorySidebarFilter.active(in: coordinator.filterState).map { $0.title(in: coordinator) }
            Text(verbatim: labels.formatted(.list(type: .and)))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
            if coordinator.showsAnnotationNote { HistoryAnnotationNote() }
            Button("Clear Filters") { coordinator.filterState = HistoryFilterState() }
                .controlSize(.small)
                .padding(.top, 4)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
