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
    @State private var isDropTargeted = false
    @FocusState private var isGridFocused: Bool

    private var showsCollectionsSection: Bool {
        switch coordinator.currentFilter {
        case .all:
            !coordinator.collections.isEmpty
        case .collections:
            true
        case .screenshots, .recordings:
            false
        }
    }

    private var isContentEmpty: Bool {
        switch coordinator.currentFilter {
        case .collections:
            coordinator.collections.isEmpty
        case .all:
            coordinator.entries.isEmpty && coordinator.collections.isEmpty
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
        .onAppear { coordinator.loadEntries() }
    }

    private var mainBrowserView: some View {
        VStack(spacing: 0) {
            filterBar
            Divider()

            if let progress = coordinator.pdfImportProgress {
                HistoryPDFImportProgressBanner(progress: progress) {
                    coordinator.cancelPDFImport()
                }
                Divider()
            }

            if let error = coordinator.pdfImportError {
                pdfImportErrorBanner(error)
                Divider()
            }

            if isContentEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            if showsCollectionsSection, !coordinator.collections.isEmpty {
                                collectionsSection
                            }

                            if coordinator.currentFilter != .collections {
                                ForEach(coordinator.groupedEntries, id: \.0) { section, entries in
                                    sectionView(title: section, count: entries.count, entries: entries)
                                }
                            }
                        }
                        .padding(16)
                        .background(GeometryReader { geo in
                            Color.clear.onAppear { updateColumns(geo.size.width) }
                                .onChange(of: geo.size.width) { _, width in updateColumns(width) }
                        })
                    }
                    .focusable()
                    .focused($isGridFocused)
                    .focusEffectDisabled()
                    .onAppear {
                        requestInitialGridFocus()
                    }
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

            Divider()
            statusBar
        }
        .overlay {
            if isDropTargeted {
                HistoryDropBorderOverlay()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handlePDFDrop)
    }

    // MARK: - Filter Bar

    private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 1) {
                filterButton("All", filter: .all, count: coordinator.entryCount(for: .all))
                filterButton("Screenshots", filter: .screenshots, count: coordinator.entryCount(for: .screenshots))
                filterButton("Recordings", filter: .recordings, count: coordinator.entryCount(for: .recordings))
                filterButton("PDFs", filter: .collections, count: coordinator.entryCount(for: .collections))
            }
            .padding(2)
            .background(.quaternary.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 6))

            Spacer()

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
                coordinator.clearAll()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Clear History")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func filterButton(_ title: LocalizedStringKey, filter: HistoryFilter, count: Int) -> some View {
        Button {
            coordinator.setFilter(filter)
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(coordinator.currentFilter == filter ? .secondary : .tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(coordinator.currentFilter == filter ? .white.opacity(0.1) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .foregroundStyle(coordinator.currentFilter == filter ? .primary : .secondary)
    }

    // MARK: - PDF Import Banners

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

    private var collectionsSection: some View {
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
                columns: [GridItem(.adaptive(minimum: 165), spacing: 12)],
                spacing: 12
            ) {
                ForEach(coordinator.collections) { summary in
                    HistoryCollectionCard(
                        summary: summary,
                        coordinator: coordinator
                    )
                }
            }
        }
    }

    // MARK: - Section

    private func sectionView(title: String, count: Int, entries: [HistoryEntry]) -> some View {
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
                    .help("Export Screenshots as PDF")
                }
            }

            let selectedShots = selectedScreenshots
            let useBatchSelection = selectedShots.count > 1

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 165), spacing: 12)],
                spacing: 12
            ) {
                ForEach(entries) { entry in
                    let isSelected = selection.contains(entry.id)
                    let collectionTargets: [HistoryEntry] = isSelected && useBatchSelection
                        ? selectedShots
                        : [entry]
                    HistoryItemView(
                        entry: entry,
                        coordinator: coordinator,
                        isSelected: isSelected,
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
        coordinator.entries.filter { selection.contains($0.id) }
    }

    private func updateColumns(_ width: CGFloat) {
        columns = HistoryGridSelection.columnCount(for: width)
    }

    private func requestInitialGridFocus() {
        guard !isContentEmpty, coordinator.activeCollection == nil else { return }
        DispatchQueue.main.async {
            guard !isContentEmpty, coordinator.activeCollection == nil else { return }
            isGridFocused = true
        }
    }

    private func select(_ id: UUID, modifiers: NSEvent.ModifierFlags) {
        isGridFocused = true
        HistoryGridSelection.applyClick(
            id: id,
            orderedIDs: coordinator.entries.map(\.id),
            modifiers: modifiers,
            selection: &selection,
            anchorID: &anchorID
        )
    }

    private func moveSelection(_ key: KeyEquivalent, extending: Bool) {
        HistoryGridSelection.move(
            key,
            extending: extending,
            columns: columns,
            orderedIDs: coordinator.entries.map(\.id),
            selection: &selection,
            anchorID: &anchorID
        )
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
        let ids = coordinator.entries.map(\.id)
        let nextID = ids.firstIndex { selection.contains($0) }
            .flatMap { first in ids.dropFirst(first).first { !selection.contains($0) } }
        selection = nextID.map { [$0] } ?? []
        anchorID = nextID
        let entryIDs = Set(entries.map(\.id))
        let cloudEntries = alsoDeleteCloud ? entries.filter { $0.cloudURL != nil } : []
        Task {
            if !cloudEntries.isEmpty {
                await withTaskGroup(of: Void.self) { group in
                    for entry in cloudEntries {
                        group.addTask {
                            await coordinator.deleteCloudCopy(for: entry)
                        }
                    }
                }
            }
            await coordinator.deleteEntries(entryIDs)?.value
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
            Text("\(itemCount) items")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            Circle()
                .fill(.tertiary)
                .frame(width: 2.5, height: 2.5)

            Text(HistoryFormatters.formattedSize(coordinator.totalSize))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            Spacer()

            let retention = HistoryRetention(rawValue: coordinator.settings.historyRetention) ?? .oneMonth
            Text("Keeping \(retention.label.lowercased())")
                .font(.system(size: 11))
                .foregroundStyle(.quaternary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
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
        HistoryFormatters.relativeString(for: summary.collection.updatedAt)
    }

    private var coverLoadKey: String {
        guard let cover = summary.coverEntry else { return "none" }
        return "\(cover.id.uuidString):\(cover.fileSize)"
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
        .task(id: coverLoadKey) {
            guard let cover = summary.coverEntry else {
                coverImage = nil
                return
            }
            if let cached = coordinator.cachedThumbnail(for: cover) {
                coverImage = cached
                return
            }
            coverImage = await coordinator.loadThumbnail(for: cover)
        }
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
            HistoryRenameCollectionSheet(
                title: $renameDraft,
                onCancel: { showRenameSheet = false },
                onSave: {
                    coordinator.renameCollection(summary.id, to: renameDraft)
                    showRenameSheet = false
                }
            )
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
