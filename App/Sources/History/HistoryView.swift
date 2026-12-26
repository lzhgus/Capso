// App/Sources/History/HistoryView.swift
import SwiftUI
import UniformTypeIdentifiers
import HistoryKit

struct HistoryGridLayout {
    static let spacing: CGFloat = 12
    static let inset: CGFloat = 16
    let columns: Int
    let cardWidth: CGFloat

    init(width: CGFloat, largestDay: Int, collections: Int = 0) {
        let largestGroup = max(largestDay, collections)
        let available = max(0, width - 2 * Self.inset)
        let capacity = max(1, Int((available + Self.spacing) / (165 + Self.spacing)))
        columns = min(capacity, max(largestGroup, 2))
        let gaps = CGFloat(columns - 1) * Self.spacing
        cardWidth = min(320, (available - gaps) / CGFloat(columns))
    }

    var items: [GridItem] {
        Array(repeating: GridItem(.fixed(cardWidth), spacing: Self.spacing), count: columns)
    }

    func destination(from current: Int, key: KeyEquivalent, count: Int) -> Int {
        let step = switch key {
        case .leftArrow: -1
        case .rightArrow: 1
        case .upArrow: -columns
        default: columns
        }
        return min(max(current + step, 0), count - 1)
    }
}

struct HistoryView: View {
    let coordinator: HistoryCoordinator
    var onQuickLook: ([URL]) -> Void = { _ in }

    @State private var selection: Set<UUID> = []
    @State private var anchorID: UUID?
    @State private var showSearch = false
    @FocusState private var searchFocused: Bool
    @State private var isDropTargeted = false
    // The scroll view contains focusable buttons. Only direct grid focus gets the outer ring.
    private enum GridFocus: Hashable {
        case grid
        case export(String)
    }
    @FocusState private var gridFocus: GridFocus?

    var groupedEntries: [(String, [HistoryEntry])] {
        let calendar = coordinator.calendar
        let now = coordinator.referenceDate
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let weekday = DateFormatter()
        let date = DateFormatter()
        for formatter in [weekday, date] {
            formatter.locale = calendar.locale ?? .current
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
        }
        weekday.dateFormat = "EEEE"
        date.setLocalizedDateFormatFromTemplate("yMMMd")
        var groups: [String: [HistoryEntry]] = [:]
        var order: [String] = []

        for entry in coordinator.entries {
            let key: String
            if calendar.isDate(entry.createdAt, inSameDayAs: today) {
                key = String(localized: "Today")
            } else if calendar.isDate(entry.createdAt, inSameDayAs: yesterday) {
                key = String(localized: "Yesterday")
            } else if let daysAgo = calendar.dateComponents([.day], from: entry.createdAt, to: now).day, daysAgo < 7 {
                key = weekday.string(from: entry.createdAt)
            } else {
                key = date.string(from: entry.createdAt)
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

    private var isContentEmpty: Bool {
        switch coordinator.currentFilter {
        case .collections:
            coordinator.collections.isEmpty
        case .all:
            coordinator.entries.isEmpty && !coordinator.showsCollectionsSection
        case .screenshots, .recordings:
            coordinator.entries.isEmpty
        }
    }

    private var selectedScreenshots: [HistoryEntry] {
        selectedEntries.filter { [.area, .fullscreen, .window, .pdfPage].contains($0.captureMode) }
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
        .background(HistoryWindowReader(coordinator: coordinator))
        .onAppear { coordinator.loadEntries() }
        .onChange(of: coordinator.entries.map(\.id)) { _, ids in
            selection.formIntersection(ids)
            if let anchorID, !ids.contains(anchorID) { self.anchorID = nil }
        }
        .onChange(of: coordinator.currentFilter) { _, _ in coordinator.resetGridFocusRing() }
        .onChange(of: showSearch) { _, _ in coordinator.resetGridFocusRing() }
        .onChange(of: coordinator.filterState) { _, _ in
            coordinator.resetGridFocusRing()
            guard let window = coordinator.browserWindow, window.isVisible else { return }
            NSAccessibility.post(
                element: window, notification: .announcementRequested,
                userInfo: [.announcement: String(localized: "Found \(coordinator.entries.count) items"),
                           .priority: NSAccessibilityPriorityLevel.medium.rawValue]
            )
        }
    }

    private var mainBrowserView: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let sidebar = coordinator.sidebar
            let inline = sidebar.inline(at: width)
            let floating = !inline && sidebar.overlay && width < 640
            VStack(spacing: 0) {
                filterBar(width: width)
                Divider()
                if coordinator.showsFilterChips(at: width) {
                    HistoryFilterChips(coordinator: coordinator)
                    Divider()
                }
                HStack(spacing: 0) {
                    if inline {
                        HistorySidebarView(coordinator: coordinator)
                            .disabled(!coordinator.sidebarEnabled)
                            .opacity(coordinator.sidebarEnabled ? 1 : 0.45)
                        Divider()
                    }
                    VStack(spacing: 0) {
                        if coordinator.showsAnnotationNote && !coordinator.showsNoMatches {
                            HistoryAnnotationNote()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                            Divider()
                        }
                        if let progress = coordinator.pdfImportProgress {
                            pdfImportProgressBanner(progress)
                            Divider()
                        }

                        if let error = coordinator.pdfImportError {
                            pdfImportErrorBanner(error)
                            Divider()
                        }

                        browserContent
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .disabled(floating)
                }
                .overlay(alignment: .leading) {
                    if floating {
                        ZStack(alignment: .leading) {
                            Color.black.opacity(0.1)
                                .onTapGesture { sidebar.overlay = false }
                            HistorySidebarView(coordinator: coordinator)
                                .background(.regularMaterial)
                                .shadow(color: .black.opacity(0.12), radius: 6)
                                .onExitCommand { sidebar.overlay = false }
                        }
                    }
                }
                Divider()
                statusBar
                    .contentShape(Rectangle())
                    .onTapGesture { sidebar.overlay = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
                coordinator.refreshAgentAccess()
            }
            .onChange(of: width >= 640) { _, _ in sidebar.overlay = false }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handlePDFDrop)
    }

    @ViewBuilder
    private var browserContent: some View {
        if coordinator.showsNoMatches {
            HistoryNoMatchesView(coordinator: coordinator)
        } else if isContentEmpty {
            emptyState
        } else {
            let groups = groupedEntries
            let largestDay = groups.map { $0.1.count }.max() ?? 0
            let pdfCount = coordinator.showsCollectionsSection ? coordinator.collections.count : 0
            GeometryReader { geometry in
                let layout = HistoryGridLayout(width: geometry.size.width, largestDay: largestDay, collections: pdfCount)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            if coordinator.showsCollectionsSection, !coordinator.collections.isEmpty {
                                collectionsSection(layout)
                            }

                            if coordinator.currentFilter != .collections {
                                ForEach(groups, id: \.0) { section, entries in
                                    sectionView(title: section, count: entries.count, entries: entries, layout: layout)
                                }
                            }
                        }
                        .padding(HistoryGridLayout.inset)
                    }
                    .task {
                        guard let id = coordinator.returnToCollectionID else { return }
                        coordinator.returnToCollectionID = nil
                        if coordinator.showsCollectionsSection {
                            await Task.yield()
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                    .focusable()
                    .focused($gridFocus, equals: .grid)
                    .onChange(of: gridFocus) { _, focused in
                        coordinator.gridFocusChanged(isFocused: focused == .grid, hasSelection: !selection.isEmpty)
                    }
                    .onChange(of: selection.isEmpty) { _, _ in coordinator.resetGridFocusRing() }
                    .onDisappear { coordinator.resetGridFocusRing() }
                    .focusEffectDisabled()
                    .overlay {
                        if gridFocus == .grid && selection.isEmpty && coordinator.showsGridFocusRing {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                                .padding(3)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                        moveSelection(press.key, extending: press.modifiers.contains(.shift), layout: layout)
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
        }
    }

    // MARK: - Filter Bar

    private func filterBar(width: CGFloat) -> some View {
        let compact = width < 640
        let expanded = coordinator.sidebar.inline(at: width) || coordinator.sidebar.overlay
        let label = expanded ? String(localized: "Hide Sidebar") : String(localized: "Show Sidebar")
        let header = HStack(spacing: compact ? 5 : 8) {
            Button { coordinator.sidebar.toggle(at: width) } label: {
                Image(systemName: "sidebar.leading")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("s", modifiers: [.control, .command])
            .help(label)
            .accessibilityLabel(label)
            .disabled(!coordinator.sidebarEnabled)
            HStack(spacing: 1) {
                filterButton(compact: compact, "All", filter: .all, count: coordinator.entryCount(for: .all))
                filterButton(compact: compact, "Screenshots", filter: .screenshots, count: coordinator.entryCount(for: .screenshots))
                filterButton(compact: compact, "Recordings", filter: .recordings, count: coordinator.entryCount(for: .recordings))
                filterButton(compact: compact, "PDFs", filter: .collections, count: coordinator.entryCount(for: .collections))
            }
            .padding(2)
            .background(.quaternary.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .fixedSize()

        return VStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack { header; actions(.full) }
                HStack { header; actions(.searchIcon) }
                HStack { header; actions(.importIcon) }
                HStack(spacing: 4) { header; actions(.icons) }
                VStack(alignment: .leading, spacing: 6) { header; actions(.icons) }
            }
        }
        .padding(.horizontal, compact ? 8 : 16)
        .padding(.vertical, 8)
        .onChange(of: coordinator.sidebarEnabled) { _, enabled in
            if !enabled { showSearch = false }
        }
    }

    private enum ToolbarStyle { case full, searchIcon, importIcon, icons }

    private func actions(_ style: ToolbarStyle) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: style == .icons ? 4 : 8) {
                appMenu(iconOnly: style == .icons)
                    .disabled(!coordinator.sidebarEnabled)
                Spacer(minLength: 0)
                if style == .full {
                    searchBox(inPopover: false)
                        .frame(width: 190)
                        .disabled(!coordinator.sidebarEnabled)
                } else {
                    Button {
                        showSearch = true
                    } label: {
                        Image(systemName: coordinator.searchText.isEmpty ? "magnifyingglass" : "magnifyingglass.circle.fill")
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("f", modifiers: .command)
                    .help("Search apps and titles")
                    .accessibilityLabel("Search apps and titles")
                    .disabled(!coordinator.sidebarEnabled)
                    .popover(isPresented: $showSearch) {
                        searchBox(inPopover: true).frame(width: 228).padding(10)
                    }
                }
                pdfActions
                    .labelStyle(HistoryActionLabelStyle(iconOnly: style == .importIcon || style == .icons))
                    .fixedSize()
            }
        }
    }

    private func appMenu(iconOnly: Bool) -> some View {
        let result = coordinator.filtered
        let label = coordinator.filterState.app ?? String(localized: "All Apps")
        return Menu {
            Picker("App", selection: Binding(get: { coordinator.filterState.app }, set: { coordinator.filterState.app = $0 })) {
                Text(verbatim: "\(String(localized: "All Apps")) (\(result.allApps.formatted()))").tag(String?.none)
                ForEach(result.appNames, id: \.self) { app in
                    Text(verbatim: "\(app) (\(result.apps[app, default: 0].formatted()))")
                        .foregroundStyle(result.apps[app] == 0 ? .secondary : .primary)
                        .tag(Optional(app))
                }
            }
            .pickerStyle(.inline)
        } label: {
            if iconOnly {
                Image(systemName: coordinator.filterState.app == nil ? "app" : "app.fill")
            } else {
                Text(verbatim: coordinator.filterState.app ?? String(localized: "App"))
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .controlSize(.small)
        .frame(width: iconOnly ? 38 : coordinator.filterState.app == nil ? 64 : 116)
        .help(label)
        .accessibilityLabel(label)
    }

    private func searchBox(inPopover: Bool) -> some View {
        HStack(spacing: 5) {
            if inPopover {
                // AppKit chooses the first focusable control when opening the popover.
                Image(systemName: "magnifyingglass")
                    .accessibilityHidden(true)
                    .onTapGesture { searchFocused = true }
            } else {
                Button {
                    // A Tab-focused grid can retain focus when resizing reveals the inline field.
                    gridFocus = nil
                    searchFocused = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .keyboardShortcut("f", modifiers: .command)
                .accessibilityLabel("Search apps and titles")
            }
            TextField("Search apps and titles", text: Binding(
                get: { coordinator.searchText }, set: { coordinator.updateSearch($0) }
            ))
            .textFieldStyle(.plain)
            .focused($searchFocused)
            .onExitCommand {
                if coordinator.escapeSearch() {
                    showSearch = false
                    searchFocused = false
                    // Let the field editor finish resigning before moving focus to the grid.
                    Task { @MainActor in
                        await Task.yield()
                        gridFocus = .grid
                    }
                }
            }
            if !coordinator.searchText.isEmpty {
                Button { coordinator.updateSearch("") } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .accessibilityLabel("Clear Search")
            }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12))
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder private var pdfActions: some View {
        if !selectedScreenshots.isEmpty {
            Button {
                coordinator.exportAsPDF(selectedScreenshots)
            } label: {
                Label(
                    String(localized: "Export PDF (\(selectedScreenshots.count))"),
                    systemImage: "doc.richtext"
                )
                .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Export Selected Screenshots as PDF")
        }

        Button {
            coordinator.importPDFWithPanel()
        } label: {
            Label(String(localized: "Import PDF"), systemImage: "doc.badge.plus")
                .font(.system(size: 11.5, weight: .medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help("Import a PDF file into Screenshot History")

        Button {
            confirmClearHistory()
        } label: {
            Image(systemName: "trash")
                .font(.system(size: 12))
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("Clear History")
    }


    private func filterButton(compact: Bool, _ title: LocalizedStringKey, filter: HistoryFilter, count: Int) -> some View {
        Button {
            coordinator.setFilter(filter)
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(coordinator.currentFilter == filter ? .secondary : .tertiary)
            }
            .padding(.horizontal, compact ? 5 : 12)
            .padding(.vertical, 5)
            .background(coordinator.currentFilter == filter ? .white.opacity(0.1) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .lineLimit(1)
        .foregroundStyle(coordinator.currentFilter == filter ? .primary : .secondary)
    }

    // MARK: - PDF Import Banners

    private func pdfImportProgressBanner(_ progress: HistoryCoordinator.PDFImportProgress) -> some View {
        HStack(spacing: 10) {
            ProgressView(value: progress.fraction)
                .frame(width: 120)
            Text("Importing \(progress.fileName) (\(progress.completedPages)/\(progress.totalPages))…")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button("Cancel") {
                coordinator.cancelPDFImport()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11.5, weight: .medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.25))
    }

    private func pdfImportErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12))
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button {
                coordinator.dismissPDFImportError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.1))
    }

    // MARK: - Collections Section

    private func collectionsSection(_ layout: HistoryGridLayout) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("PDF Collections")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(0.5)

                Rectangle()
                    .fill(.quaternary)
                    .frame(height: 0.5)

                Text("\(coordinator.collections.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            LazyVGrid(
                columns: layout.items,
                alignment: .leading,
                spacing: HistoryGridLayout.spacing
            ) {
                ForEach(coordinator.collections) { summary in
                    HistoryCollectionCard(
                        summary: summary,
                        coordinator: coordinator
                    )
                    .id(summary.id)
                }
            }
        }
    }

    // MARK: - Section

    private func sectionView(title: String, count: Int, entries: [HistoryEntry], layout: HistoryGridLayout) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(0.5)

                Rectangle()
                    .fill(.quaternary)
                    .frame(height: 0.5)

                Text("\(count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)

                if entries.contains(where: { [.area, .fullscreen, .window].contains($0.captureMode) }) {
                    Button {
                        coordinator.exportAsPDF(entries)
                    } label: {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .focused($gridFocus, equals: .export(title))
                    .help("Export Screenshots as PDF")
                }
            }

            LazyVGrid(
                columns: layout.items,
                alignment: .leading,
                spacing: HistoryGridLayout.spacing
            ) {
                ForEach(entries) { entry in
                    let collectionTargets: [HistoryEntry] = selection.contains(entry.id) && selectedScreenshots.count > 1
                        ? selectedScreenshots
                        : [entry]
                    HistoryItemView(
                        entry: entry,
                        coordinator: coordinator,
                        isSelected: selection.contains(entry.id),
                        entriesForCollectionAction: collectionTargets
                    )
                    .id(entry.id)
                    .simultaneousGesture(TapGesture().onEnded {
                        select(entry.id, modifiers: NSEvent.modifierFlags)
                    })
                }
            }
        }
    }

    // MARK: - Drop Handling

    private func handlePDFDrop(providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }

        Task { @MainActor in
            var urls: [URL] = []
            for provider in matching {
                if let url = await Self.loadFileURL(from: provider) {
                    urls.append(url)
                }
            }
            let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
            if !pdfs.isEmpty {
                coordinator.importPDFFiles(pdfs)
            }
        }
        return true
    }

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

    // MARK: - Selection

    private var selectedEntries: [HistoryEntry] {
        coordinator.visibleSelection(selection)
    }

    private func select(_ id: UUID, modifiers: NSEvent.ModifierFlags) {
        gridFocus = .grid
        let ids = coordinator.entries.map(\.id)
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

    private func moveSelection(_ key: KeyEquivalent, extending: Bool, layout: HistoryGridLayout) {
        let ids = coordinator.entries.map(\.id)
        guard !ids.isEmpty else { return }
        guard let current = anchorID.flatMap(ids.firstIndex(of:)) else {
            selection = [ids[0]]
            anchorID = ids[0]
            return
        }
        let next = ids[layout.destination(from: current, key: key, count: ids.count)]
        if extending {
            selection.insert(next)
        } else {
            selection = [next]
        }
        anchorID = next
    }

    static func clearHistoryAlert(_ summary: HistoryCoordinator.ClearSummary) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete all history from this Mac?")
        var message = String(localized: "Screenshots: \(summary.screenshots) · Recordings: \(summary.recordings) · PDF collections: \(summary.collections)")
        if summary.filtered {
            message += "\n" + String(localized: "This includes items not currently shown.")
        }
        alert.informativeText = message
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        let clear = alert.addButton(withTitle: String(localized: "Clear History"))
        clear.hasDestructiveAction = true
        clear.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        let escape = ClearHistoryEscapeHandler()
        escape.cancelButton = cancel
        alert.window.contentView?.addSubview(escape)
        return alert
    }

    // The default button uses Return as its only key equivalent. Handle Escape in this sheet alone.
    private final class ClearHistoryEscapeHandler: NSView {
        weak var cancelButton: NSButton?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let cancelButton else { return super.performKeyEquivalent(with: event) }
            cancelButton.performClick(nil)
            return true
        }
    }

    private func confirmClearHistory() {
        guard let window = coordinator.browserWindow else { return }
        let summary = coordinator.clearSummary
        Self.clearHistoryAlert(summary).beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            // A capture or import may have finished while the sheet was open.
            coordinator.loadEntries()
            guard coordinator.clearSummary == summary else {
                confirmClearHistory()
                return
            }
            coordinator.clearAll()
        }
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
        let canDeleteFromCloud = coordinator.shareCoordinator != nil && entries.contains { $0.cloudURL != nil }
        let cloudBox = canDeleteFromCloud
            ? NSButton(checkboxWithTitle: String(localized: "Also delete from cloud"), target: nil, action: nil)
            : nil
        cloudBox?.state = .on
        alert.accessoryView = cloudBox
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let alsoDeleteCloud = cloudBox?.state == .on
        let ids = coordinator.entries.map(\.id)
        let nextID = ids.firstIndex { selection.contains($0) }
            .flatMap { first in ids.dropFirst(first).first { !selection.contains($0) } }
        selection = nextID.map { [$0] } ?? []
        anchorID = nextID
        for entry in entries { coordinator.recordingExports.cancel(entry.id) }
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
            Spacer()
            if coordinator.currentFilter == .collections {
                Image(systemName: "doc.richtext")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 4)
                Text("No PDF collections yet")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("Import or drop a PDF to annotate pages, interleave screenshots, and export back to PDF")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                Button("Import PDF…") {
                    coordinator.importPDFWithPanel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.top, 6)
            } else {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 4)
                Text("No captures yet")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("Your screenshots, recordings, and imported PDFs will appear here")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Status Bar

    private var statusBar: some View {
        HStack(spacing: 6) {
            let itemCount = coordinator.currentFilter == .collections
                ? coordinator.collections.count
                : coordinator.entries.count + (coordinator.currentFilter == .all ? coordinator.collections.count : 0)
            if coordinator.filterState.isActive && coordinator.currentFilter != .collections {
                Text("Found \(coordinator.entries.count) items · \(coordinator.allEntries.count) total")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Text("\(itemCount) items")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)

                Circle()
                    .fill(.tertiary)
                    .frame(width: 2.5, height: 2.5)

                Text(formattedSize(coordinator.totalSize))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            let retention = HistoryRetention(rawValue: coordinator.settings.historyRetention) ?? .oneMonth
            let duration: LocalizedStringKey = switch retention {
            case .oneWeek: "Keeping 1 week"
            case .twoWeeks: "Keeping 2 weeks"
            case .oneMonth: "Keeping 1 month"
            case .unlimited: "Keeping indefinitely"
            }
            Text(duration)
                .font(.system(size: 11))
                .foregroundStyle(.quaternary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }

    private func formattedSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - PDF Collection Card

private struct HistoryCollectionCard: View {
    let summary: HistoryCollectionSummary
    let coordinator: HistoryCoordinator

    @State private var isHovered = false
    @State private var coverImage: NSImage?
    @State private var showRenameSheet = false
    @State private var renameDraft = ""

    private var timeString: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: summary.collection.updatedAt, relativeTo: Date())
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(.white.opacity(0.05))
                        .offset(x: 3, y: -3)
                        .scaleEffect(0.96)

                    coverView
                        .frame(maxWidth: .infinity)
                        .aspectRatio(16.0 / 10.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                // PDF Deck badge
                HStack(spacing: 3) {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text("\(summary.pageCount)")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.purple.opacity(0.88))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .padding(6)

                if isHovered {
                    HStack(spacing: 5) {
                        cardActionButton("folder", help: String(localized: "Open PDF Collection")) {
                            coordinator.openCollection(summary.id)
                        }
                        cardActionButton("square.and.arrow.up", help: String(localized: "Export PDF")) {
                            coordinator.exportCollectionAsPDF(summary.collection)
                        }
                        cardActionButton("trash", help: String(localized: "Delete Collection")) {
                            confirmDeleteCollection()
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.white.opacity(isHovered ? 0.14 : 0.06), lineWidth: 0.5)
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(summary.collection.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    Text(timeString)
                    Circle()
                        .fill(.tertiary)
                        .frame(width: 2, height: 2)
                    Text("\(summary.pageCount) pages")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
        }
        .background(.white.opacity(isHovered ? 0.07 : 0.035))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.white.opacity(isHovered ? 0.14 : 0.06), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(isHovered ? 0.22 : 0), radius: 8, y: 2)
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(.easeInOut(duration: 0.15), value: isHovered)
        .onHover { isHovered = $0 }
        .onTapGesture {
            coordinator.openCollection(summary.id)
        }
        .onAppear { loadCover() }
        .onChange(of: summary.coverEntry?.id) { _, _ in loadCover() }
        .onChange(of: summary.coverEntry?.fileSize) { _, _ in loadCover() }
        .contextMenu {
            Button("Open") { coordinator.openCollection(summary.id) }
            Button("Export PDF…") { coordinator.exportCollectionAsPDF(summary.collection) }
            Button("Rename…") {
                renameDraft = summary.collection.title
                showRenameSheet = true
            }
            Divider()
            Button("Delete Collection", role: .destructive) {
                confirmDeleteCollection()
            }
        }
        .sheet(isPresented: $showRenameSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename PDF Collection")
                    .font(.system(size: 14, weight: .semibold))
                TextField("Collection Title", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Cancel") { showRenameSheet = false }
                    Button("Save") {
                        coordinator.renameCollection(summary.id, to: renameDraft)
                        showRenameSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 300)
        }
    }

    @ViewBuilder
    private var coverView: some View {
        if let coverImage {
            Image(nsImage: coverImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            Rectangle()
                .fill(.quaternary.opacity(0.3))
                .overlay {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 22))
                        .foregroundStyle(.quaternary)
                }
        }
    }

    private func cardActionButton(_ systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.58))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func loadCover() {
        guard let cover = summary.coverEntry,
              let url = coordinator.thumbnailURL(for: cover) else {
            coverImage = nil
            return
        }
        coverImage = NSImage(contentsOf: url)
    }

    private func confirmDeleteCollection() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete PDF collection \"\(summary.collection.title)\"?")
        alert.informativeText = String(localized: "Imported PDF pages will be removed. Regular screenshots from your history will be kept.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        coordinator.deleteCollection(summary.id)
    }
}

private struct HistoryActionLabelStyle: LabelStyle {
    let iconOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            if !iconOnly { configuration.title }
        }
    }
}

/// Track the existing host without changing the window's Quick Look or activation behavior.
private struct HistoryWindowReader: NSViewRepresentable {
    let coordinator: HistoryCoordinator

    final class Probe: NSView {
        weak var history: HistoryCoordinator?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            history?.browserWindow = window
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.history = coordinator
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {}
}
