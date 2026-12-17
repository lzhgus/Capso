// App/Sources/History/HistorySharedComponents.swift
import AppKit
import SwiftUI
import HistoryKit

/// Cached formatters for History views (MainActor-isolated to avoid allocating
/// DateFormatter / RelativeDateTimeFormatter / ByteCountFormatter inside SwiftUI bodies).
@MainActor
enum HistoryFormatters {
    static let weekday: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE"
        return formatter
    }()

    static let mediumDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, yyyy"
        return formatter
    }()

    static let relativeDate: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    static let fileSize: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func relativeString(for date: Date, relativeTo now: Date = Date()) -> String {
        relativeDate.localizedString(for: date, relativeTo: now)
    }

    static func formattedSize(_ bytes: Int64) -> String {
        fileSize.string(fromByteCount: bytes)
    }
}

/// Pure grid-selection logic shared between `HistoryView` and `HistoryCollectionDetailView`.
enum HistoryGridSelection {
    static func columnCount(for width: CGFloat) -> Int {
        max(1, Int((width - 32 + 12) / (165 + 12)))
    }

    static func applyClick(
        id: UUID,
        orderedIDs: [UUID],
        modifiers: NSEvent.ModifierFlags,
        selection: inout Set<UUID>,
        anchorID: inout UUID?
    ) {
        if modifiers.contains(.command) {
            if selection.remove(id) == nil { selection.insert(id) }
            anchorID = id
        } else if modifiers.contains(.shift), let currentAnchor = anchorID,
                  let from = orderedIDs.firstIndex(of: currentAnchor),
                  let to = orderedIDs.firstIndex(of: id) {
            selection = Set(orderedIDs[min(from, to)...max(from, to)])
        } else {
            selection = [id]
            anchorID = id
        }
    }

    static func move(
        _ key: KeyEquivalent,
        extending: Bool,
        columns: Int,
        orderedIDs: [UUID],
        selection: inout Set<UUID>,
        anchorID: inout UUID?
    ) {
        guard !orderedIDs.isEmpty else { return }
        guard let current = anchorID.flatMap(orderedIDs.firstIndex(of:)) else {
            selection = [orderedIDs[0]]
            anchorID = orderedIDs[0]
            return
        }
        let step: Int
        switch key {
        case .leftArrow: step = -1
        case .rightArrow: step = 1
        case .upArrow: step = -columns
        default: step = columns
        }
        let next = orderedIDs[min(max(current + step, 0), orderedIDs.count - 1)]
        if extending {
            selection.insert(next)
        } else {
            selection = [next]
        }
        anchorID = next
    }
}

struct HistoryPDFImportProgressBanner: View {
    let progress: HistoryCoordinator.PDFImportProgress
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ProgressView(value: progress.fraction)
                .frame(width: 120)
            Text("Importing \(progress.fileName) (\(progress.completedPages)/\(progress.totalPages))…")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button("Cancel", action: onCancel)
                .buttonStyle(.borderless)
                .font(.system(size: 11.5, weight: .medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.25))
    }
}

struct HistoryRenameCollectionSheet: View {
    @Binding var title: String
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename PDF Collection")
                .font(.system(size: 14, weight: .semibold))
            TextField("Collection Title", text: $title)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Save", action: onSave)
                    .buttonStyle(.borderedProminent)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
    }
}

struct HistoryDropBorderOverlay: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .background(Color.accentColor.opacity(0.08))
            .padding(6)
            .allowsHitTesting(false)
    }
}
