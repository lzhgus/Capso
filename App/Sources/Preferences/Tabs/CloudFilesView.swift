import AccountKit
import SwiftUI

func cloudSize(_ bytes: Int64, locale: Locale = .autoupdatingCurrent) -> String {
    // Storage limits use binary units on the server.
    bytes.formatted(.byteCount(style: .memory, spellsOutZero: false).locale(locale))
}

private struct ReviewDot: View {
    var body: some View {
        Circle().fill(.orange).frame(width: 8, height: 8)
            .accessibilityHidden(true).allowsHitTesting(false)
    }
}

struct CloudStorageCard: View {
    let usage: CloudAccount.Storage
    let active: Bool
    var needsReview = false
    let manage: () -> Void

    var body: some View {
        SettingGroup(title: "Storage") {
            SettingCard {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        if active {
                            Text("\(cloudSize(usage.usedBytes)) of \(cloudSize(usage.quotaBytes)) used")
                            ProgressView(value: min(1, Double(usage.usedBytes) / Double(usage.quotaBytes)))
                                .progressViewStyle(.linear)
                        } else {
                            Text("\(cloudSize(usage.usedBytes)) used")
                            Text("New uploads are off. You can still delete files.")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    .font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Manage Files…", action: manage)
                        .overlay(alignment: .topTrailing) {
                            if needsReview {
                                ReviewDot().offset(x: 2, y: -2)
                            }
                        }
                        .accessibilityHint(needsReview ? Text("Review public files") : Text(""))
                        .help(needsReview ? Text("Review public files") : Text("Manage Files…"))
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
            }
        }
    }
}

@MainActor @Observable
final class CloudFileList {
    private(set) var items: [CloudFilePage.Item] = []
    private(set) var cursor: UUID?
    private(set) var busy = false
    private(set) var loadFailed = false
    private(set) var deleteFailed = false

    private var reviewSnapshot: Set<UUID> = []

    func load(_ account: CloudAccount, reviews: UploadReviews? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        loadFailed = false
        do {
            try await account.restoreUploadSession()
            if cursor == nil { reviewSnapshot = reviews?.ids ?? [] }
            let page = try await account.files(cursor: cursor)
            var ids = Set(items.map(\.id))
            items += page.items.filter { ids.insert($0.id).inserted }
            cursor = page.nextCursor
            if cursor == nil, let reviews, reviews.owner == account.accountID {
                reviews.reconcile(snapshot: reviewSnapshot, present: Set(items.map(\.id)))
            }
        } catch {
            loadFailed = true
        }
    }

    func delete(_ file: CloudFilePage.Item, from account: CloudAccount, removed: (URL?) -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        deleteFailed = false
        do {
            try await account.deleteFile(file.id)
            items.removeAll { $0.id == file.id }
            removed(file.link)
        } catch {
            deleteFailed = true
        }
    }

    nonisolated static func linksActive(until date: Date?, now: Date) -> Bool {
        date.map { $0 > now } ?? false
    }

    nonisolated static func linksActive(_ status: CloudAccount.Status?, now: Date = .now) -> Bool {
        linksActive(until: status?.availableUntil, now: now) || linksActive(until: status?.storage?.linksUntil, now: now)
    }

    // Missing or ambiguous status is not evidence that links have stopped working.
    nonisolated static func linksOff(_ status: CloudAccount.Status?, state: CloudAccount.State, now: Date = .now) -> Bool {
        guard state == .signedIn, let status, !status.isUnrecognized, status.problem == nil,
              status.availableUntil == nil else { return false }
        return status.refund.state == .refunded || (status.storage?.linksUntil != nil && !linksActive(status, now: now))
    }

    static func copy(_ file: CloudFilePage.Item, to board: NSPasteboard) -> Bool {
        guard let link = file.link else { return false }
        board.clearContents()
        return board.setString(link.absoluteString, forType: .string)
    }
}

struct CloudFilesView: View {
    let account: CloudAccount
    let reviews: UploadReviews?
    @State private var list = CloudFileList()
    @State private var confirming: CloudFilePage.Item?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CloudFilesContent(items: list.items, pending: reviews?.ids ?? [], kinds: reviews?.kinds ?? [:],
                          state: account.state, status: account.status, keep: { reviews?.resolve($0) },
                          busy: list.busy, hasMore: list.cursor != nil,
                          loadFailed: list.loadFailed, deleteFailed: list.deleteFailed,
                          load: { Task { await list.load(account, reviews: reviews) } },
                          delete: { confirming = $0 }, done: { dismiss() })
            .task { await list.load(account, reviews: reviews) }
            .alert("Delete this file?", isPresented: Binding(
                get: { confirming != nil }, set: { if !$0 { confirming = nil } }
            ), presenting: confirming) { file in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    Task {
                        await list.delete(file, from: account) { url in
                            reviews?.resolve(file.id)
                            if let url { AppDelegate.shared?.historyCoordinator?.removeUploadedLink(url) }
                            CloudAccess.shared.notices.spaceFreed()
                        }
                        if !list.deleteFailed { await account.refreshStatus() }
                    }
                }
            } message: { _ in Text("Deleting a file also turns off its link.") }
    }
}

struct CloudFilesContent: View {
    let items: [CloudFilePage.Item]
    var pending: Set<UUID> = []
    var kinds: [UUID: UploadResult.Kind] = [:]
    let state: CloudAccount.State
    let status: CloudAccount.Status?

    var keep: (UUID) -> Void = { _ in }
    var busy = false
    var hasMore = false
    var loadFailed = false
    var deleteFailed = false
    let load: () -> Void
    let delete: (CloudFilePage.Item) -> Void
    let done: () -> Void
    @Environment(\.locale) private var locale
    @State private var copied: UUID?

    var copyHelp: String? {
        CloudFileList.linksOff(status, state: state) ? String(localized: "This link is off right now.") : nil
    }

    var copiedTitle: String {
        CloudFileList.linksOff(status, state: state) ? String(localized: "Copied · link is off") : String(localized: "Link copied")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Cloud Files").font(.headline)
            Text("Deleting a file also turns off its link.").foregroundStyle(.secondary)
            if deleteFailed { Text("File not deleted. Try again.").foregroundStyle(.red) }
            if items.isEmpty && !busy && !loadFailed {
                Text("No files yet.").foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                let reminders = items.count { pending.contains($0.id) }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { file in
                            if file.id != items.first?.id { Divider() }
                            VStack(alignment: .leading, spacing: 0) {
                                row(file)
                                if pending.contains(file.id) {
                                    let shared = CloudFileList.linksActive(status) && file.link != nil
                                    HStack(spacing: 6) {
                                        ReviewDot()
                                        Text(shared ? "Still public. Keep it?" : "Keep this file?")
                                            .font(.system(size: 12))
                                        Button("Keep") { keep(file.id) }
                                            .controlSize(.small)
                                            .help(shared ? Text("Keep this public file and clear the reminder.") : Text("Keep this file?"))
                                    }
                                    .padding(.leading, 58)
                                    .padding(.bottom, 10)
                                }
                            }
                        }
                    }
                }
                .frame(height: min(336, CGFloat(items.count) * 56 + CGFloat(reminders) * 32))
                .disabled(busy)
            }
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                } else if loadFailed {
                    Text("Couldn’t load files.").foregroundStyle(.secondary)
                    Button("Retry", action: load)
                } else if hasMore {
                    Button("Load More", action: load)
                }
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 520)
    }

    private func details(_ date: Date?, style: Date.FormatStyle.DateStyle, bytes: Int64) -> some View {
        let timestamp = date?.formatted(Date.FormatStyle(date: style, time: .shortened, locale: locale))
        let size = cloudSize(bytes, locale: locale)
        return Text([timestamp, size].compactMap { $0 }.joined(separator: " · "))
            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
    }

    private func row(_ file: CloudFilePage.Item) -> some View {
        let video = file.type.hasPrefix("video/") || file.type == "image/gif"
        let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(file.createdAt))
            ?? (try? Date.ISO8601FormatStyle().parse(file.createdAt))
        return HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 5).fill((video ? Color.teal : .orange).gradient)
                .frame(width: 48, height: 32)
                .overlay(Image(systemName: video ? "play.fill" : "photo").foregroundStyle(.white))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if file.type == "image/gif" {
                    Text(UploadResult.Kind.gif.label)
                } else if let kind = kinds[file.id] {
                    Text(kind.label)
                } else {
                    Text(video ? "Recording" : "Screenshot")
                }
                ViewThatFits(in: .horizontal) {
                    details(date, style: .abbreviated, bytes: file.bytes)
                        .fixedSize()
                    details(date, style: .numeric, bytes: file.bytes)
                        .minimumScaleFactor(0.8)
                }
            }
            Spacer(minLength: 0)
            Button {
                if CloudFileList.copy(file, to: .general) { copied = file.id }
            } label: {
                Text(copied == file.id ? copiedTitle : String(localized: "Copy Link"))
            }
            .fixedSize()
            .help(file.link == nil ? "" : copyHelp ?? "")
            .disabled(file.link == nil)
            .task(id: copied == file.id) {
                guard copied == file.id else { return }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled, copied == file.id { copied = nil }
            }
            Button("Delete", role: .destructive) { delete(file) }.fixedSize()
        }
        .frame(minHeight: 55)
    }
}
