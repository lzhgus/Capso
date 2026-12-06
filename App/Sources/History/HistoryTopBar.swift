// App/Sources/History/HistoryTopBar.swift
import SwiftUI

/// Which captures the history shows.
enum HistoryTab: CaseIterable, Hashable {
    case all, screenshots, recordings

    var title: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .screenshots: "Shots"
        case .recordings: "Recordings"
        }
    }
}

/// The floating glass bar at the top of history: tabs, text search and
/// clear all, all as capsules of one height.
struct HistoryTopBar: View {
    @Binding var tab: HistoryTab
    @Binding var query: String
    /// Captures whose text is still being read, shown while searching.
    var readingCount: Int
    var onClearAll: () -> Void

    static let height: CGFloat = 30

    var body: some View {
        HStack(spacing: 8) {
            tabs
            searchField
            Spacer(minLength: 0)
            clearButton
        }
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(HistoryTab.allCases, id: \.self) { item in
                Button {
                    tab = item
                } label: {
                    Text(item.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(tab == item ? .primary : .secondary)
                        .padding(.horizontal, 12)
                        .frame(height: Self.height - 6)
                        .background {
                            if tab == item {
                                Capsule().fill(.primary.opacity(0.12))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 3)
        .frame(height: Self.height)
        .liquidGlass(in: Capsule())
        .animation(.easeOut(duration: 0.18), value: tab)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("Search text", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !query.isEmpty {
                if readingCount > 0 {
                    ProgressView()
                        .controlSize(.mini)
                        .help(Text("Reading text… \(readingCount) left"))
                }
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(width: 210, height: Self.height)
        .liquidGlass(in: Capsule())
    }

    private var clearButton: some View {
        Button(action: onClearAll) {
            Label("Clear All", systemImage: "trash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.red)
                .padding(.horizontal, 12)
                .frame(height: Self.height)
                .liquidGlass(in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
