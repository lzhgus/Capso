// App/Sources/History/HistoryView.swift
import SwiftUI
import UniformTypeIdentifiers
import HistoryKit

struct HistoryView: View {
    let coordinator: HistoryCoordinator
    var onQuickLook: ([URL]) -> Void = { _ in }

    @State private var selection: Set<UUID> = []
    @State private var anchorID: UUID?
    @State private var columns = 1
    @State private var query = ""
    /// Cards fly away at once; the history is only cleared after the undo
    /// window passes.
    @State private var clearingIDs: Set<UUID> = []
    @State private var clearTask: Task<Void, Never>?
    @FocusState private var isGridFocused: Bool

    private static let cardMinWidth: CGFloat = 180
    private static let gridSpacing: CGFloat = 14
    private static let undoSeconds: Double = 5

    private var tab: Binding<HistoryTab> {
        Binding {
            switch coordinator.currentFilter {
            case .screenshots: .screenshots
            case .recordings: .recordings
            case .all, .collections: .all
            }
        } set: { newTab in
            selection = []
            anchorID = nil
            switch newTab {
            case .all: coordinator.setFilter(.all)
            case .screenshots: coordinator.setFilter(.screenshots)
            case .recordings: coordinator.setFilter(.recordings)
            }
        }
    }

    /// The captures on screen: the current tab, narrowed by the search.
    private var visibleEntries: [HistoryEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return coordinator.entries }
        return coordinator.entries.filter { coordinator.textIndex.matches($0, query: trimmed) }
    }

    private var groupedEntries: [(String, [HistoryEntry])] {
        let calendar = Calendar.current
        let now = Date()
        var groups: [String: [HistoryEntry]] = [:]
        var order: [String] = []

        for entry in visibleEntries {
            let key: String
            if calendar.isDateInToday(entry.createdAt) {
                key = String(localized: "Today")
            } else if calendar.isDateInYesterday(entry.createdAt) {
                key = String(localized: "Yesterday")
            } else if let daysAgo = calendar.dateComponents([.day], from: entry.createdAt, to: now).day, daysAgo < 7 {
                let formatter = DateFormatter()
                formatter.setLocalizedDateFormatFromTemplate("EEEE")
                key = formatter.string(from: entry.createdAt)
            } else {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                key = formatter.string(from: entry.createdAt)
            }

            if groups[key] == nil {
                order.append(key)
            }
            groups[key, default: []].append(entry)
        }

        return order.compactMap { key in
            guard let entries = groups[key] else { return nil }
            return (key, entries)
        }
    }

    var body: some View {
        Group {
            if let activeCollection = coordinator.activeCollection {
                HistoryCollectionDetailView(
                    collection: activeCollection,
                    coordinator: coordinator,
                    onQuickLook: onQuickLook
                )
            } else {
                mainBrowserView
            }
        }
        .onAppear {
            // PDF collections are no longer shown in history.
            if coordinator.currentFilter == .collections {
                coordinator.setFilter(.all)
            } else {
                coordinator.loadEntries()
            }
        }
    }

    private var mainBrowserView: some View {
        ZStack(alignment: .top) {
            if visibleEntries.isEmpty {
                emptyState
            } else {
                grid
            }

            HistoryTopBar(
                tab: tab,
                query: $query,
                readingCount: coordinator.textIndex.pendingCount,
                onClearAll: clearAllWithUndo
            )
            // Sits in the title bar row, beside the window buttons.
            .padding(.leading, 78)
            .padding(.trailing, 14)
            .padding(.top, 11)
        }
        // Quitting during the undo time still clears what was shown as cleared.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            if !clearingIDs.isEmpty { commitClear() }
        }
        .overlay(alignment: .bottom) {
            if !clearingIDs.isEmpty {
                undoToast
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var grid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    let sections = groupedEntries
                    let offsets = sectionOffsets(sections)
                    ForEach(Array(sections.enumerated()), id: \.element.0) { index, section in
                        sectionView(title: section.0, entries: section.1, firstIndex: offsets[index])
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 58)
                .padding(.bottom, 24)
                .background(GeometryReader { geo in
                    Color.clear.onAppear { updateColumns(geo.size.width) }
                        .onChange(of: geo.size.width) { _, width in updateColumns(width) }
                })
            }
            .scrollEdgeEffectStyleIfAvailable()
            .focusable()
            .focused($isGridFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                moveSelection(press.key, extending: press.modifiers.contains(.shift))
                if let anchorID { proxy.scrollTo(anchorID) }
                return .handled
            }
            .onKeyPress(.space) {
                onQuickLook(selectedEntries.compactMap { coordinator.fullImageURL(for: $0) })
                return .handled
            }
            // The Mac backspace key sends U+007F, not `.delete` (U+0008).
            .onKeyPress(keys: [.delete, .deleteForward, KeyEquivalent("\u{7F}")]) { _ in
                guard !selection.isEmpty else { return .ignored }
                confirmDelete(selectedEntries)
                return .handled
            }
        }
    }

    // MARK: - Section

    private func sectionOffsets(_ sections: [(String, [HistoryEntry])]) -> [Int] {
        var offsets: [Int] = []
        var running = 0
        for section in sections {
            offsets.append(running)
            running += section.1.count
        }
        return offsets
    }

    private func sectionView(title: String, entries: [HistoryEntry], firstIndex: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: Self.cardMinWidth), spacing: Self.gridSpacing)],
                spacing: Self.gridSpacing
            ) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { offset, entry in
                    HistoryItemView(
                        entry: entry,
                        coordinator: coordinator,
                        isSelected: selection.contains(entry.id)
                    )
                    .id(entry.id)
                    .simultaneousGesture(TapGesture().onEnded {
                        select(entry.id, modifiers: NSEvent.modifierFlags)
                    })
                    .modifier(FlyAway(isGone: clearingIDs.contains(entry.id), order: firstIndex + offset))
                }
            }
        }
    }

    // MARK: - Clear all

    private func clearAllWithUndo() {
        guard clearingIDs.isEmpty else { return }
        let ids = coordinator.allEntryIDs()
        guard !ids.isEmpty else { return }
        selection = []
        anchorID = nil
        withAnimation(.easeOut(duration: 0.25)) { clearingIDs = ids }
        clearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.undoSeconds))
            guard !Task.isCancelled else { return }
            commitClear()
        }
    }

    private func undoClear() {
        clearTask?.cancel()
        clearTask = nil
        withAnimation(.spring(duration: 0.45, bounce: 0.25)) { clearingIDs = [] }
    }

    private func commitClear() {
        clearTask?.cancel()
        clearTask = nil
        let ids = clearingIDs
        clearingIDs = []
        coordinator.deleteEntries(ids: ids)
    }

    private var undoToast: some View {
        HStack(spacing: 12) {
            Text("Cleared \(clearingIDs.count) captures")
                .font(.system(size: 12, weight: .medium))
            Button("Undo", action: undoClear)
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tint)
        }
        .padding(.horizontal, 16)
        .frame(height: HistoryTopBar.height + 4)
        .liquidGlass(in: Capsule())
    }

    // MARK: - Selection

    private var selectedEntries: [HistoryEntry] {
        selectableEntries.filter { selection.contains($0.id) }
    }

    /// Cards flying away during Clear All are out of reach of the keyboard.
    private var selectableEntries: [HistoryEntry] {
        visibleEntries.filter { !clearingIDs.contains($0.id) }
    }

    private func updateColumns(_ width: CGFloat) {
        columns = max(1, Int((width - 36 + Self.gridSpacing) / (Self.cardMinWidth + Self.gridSpacing)))
    }

    private func select(_ id: UUID, modifiers: NSEvent.ModifierFlags) {
        isGridFocused = true
        let ids = selectableEntries.map(\.id)
        if modifiers.contains(.command) {
            if selection.remove(id) == nil { selection.insert(id) }
            anchorID = id
        } else if modifiers.contains(.shift), let anchorID,
                  let from = ids.firstIndex(of: anchorID), let to = ids.firstIndex(of: id) {
            selection = Set(ids[min(from, to)...max(from, to)])
        } else {
            selection = [id]
            anchorID = id
        }
    }

    private func moveSelection(_ key: KeyEquivalent, extending: Bool) {
        let ids = selectableEntries.map(\.id)
        guard !ids.isEmpty else { return }
        guard let current = anchorID.flatMap(ids.firstIndex(of:)) else {
            selection = [ids[0]]
            anchorID = ids[0]
            return
        }
        let step: Int
        switch key {
        case .leftArrow: step = -1
        case .rightArrow: step = 1
        case .upArrow: step = -columns
        default: step = columns
        }
        let next = ids[min(max(current + step, 0), ids.count - 1)]
        if extending {
            selection.insert(next)
        } else {
            selection = [next]
        }
        anchorID = next
    }

    private func confirmDelete(_ entries: [HistoryEntry]) {
        guard !entries.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = entries.count == 1
            ? String(localized: "Delete capture?")
            : String(localized: "Delete \(entries.count) captures?")
        alert.informativeText = String(localized: "This will remove the capture from this Mac.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let cloudBox = entries.contains { $0.cloudURL != nil }
            ? NSButton(checkboxWithTitle: String(localized: "Also delete from cloud"), target: nil, action: nil)
            : nil
        cloudBox?.state = .on
        alert.accessoryView = cloudBox
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let alsoDeleteCloud = cloudBox?.state == .on
        let ids = selectableEntries.map(\.id)
        let nextID = ids.firstIndex { selection.contains($0) }
            .flatMap { first in ids.dropFirst(first).first { !selection.contains($0) } }
        selection = nextID.map { [$0] } ?? []
        anchorID = nextID
        Task {
            for entry in entries {
                if alsoDeleteCloud, entry.cloudURL != nil {
                    await coordinator.deleteCloudCopy(for: entry)
                }
                coordinator.deleteEntry(entry)
            }
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: query.isEmpty ? "clock.arrow.circlepath" : "text.magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
            Group {
                if query.isEmpty {
                    Text("No captures yet")
                } else {
                    Text("No matches")
                }
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.secondary)
            if query.isEmpty {
                Text("Your screenshots and recordings will appear here")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            } else if coordinator.textIndex.pendingCount > 0 {
                Text("Reading text… \(coordinator.textIndex.pendingCount) left")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension HistoryView {
    static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

/// Clearing history sends the cards down and away one after another.
private struct FlyAway: ViewModifier {
    let isGone: Bool
    let order: Int

    func body(content: Content) -> some View {
        content
            .scaleEffect(isGone ? 0.25 : 1, anchor: .bottom)
            .offset(y: isGone ? 80 : 0)
            .opacity(isGone ? 0 : 1)
            .blur(radius: isGone ? 6 : 0)
            .allowsHitTesting(!isGone)
            .animation(
                isGone
                    ? .easeIn(duration: 0.32).delay(min(Double(order) * 0.025, 0.5))
                    : .spring(duration: 0.45, bounce: 0.25).delay(min(Double(order) * 0.015, 0.3)),
                value: isGone
            )
    }
}

private extension View {
    /// The soft fade under the floating bar, as in system apps.
    @ViewBuilder
    func scrollEdgeEffectStyleIfAvailable() -> some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
#else
        self
#endif
    }
}
