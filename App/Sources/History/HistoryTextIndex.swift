// App/Sources/History/HistoryTextIndex.swift
import Foundation
import ImageIO
import Observation
import Vision
import HistoryKit

/// The text found in each capture, so history can be searched by what is
/// written in the pictures. Text is read once per capture with Vision and
/// kept next to the history database.
@MainActor
@Observable
final class HistoryTextIndex {
    /// Text read from one capture, with the modification time of the image
    /// it came from, so an edited capture is read again.
    private struct Record: Codable {
        var text: String
        var stamp: Double
    }

    private struct Item {
        let id: UUID
        let url: URL
        let stamp: Double
    }

    private var records: [UUID: Record] = [:]
    /// Captures still waiting to be read.
    private(set) var pendingCount = 0

    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var loaded = false
    /// Captures in history now; text read for anything else is dropped.
    @ObservationIgnored private var liveIDs: Set<UUID> = []
    /// Bumped by `clear()` so a read already under way is thrown away.
    @ObservationIgnored private var generation = 0
    /// The newest history seen while a read was running, read next.
    @ObservationIgnored private var queued: [Item]?

    /// Matches the index to `entries` (the whole history) and reads the
    /// captures that are new or changed since they were read, newest first.
    func update(entries: [HistoryEntry], storageDirectory: URL, imageURL: (HistoryEntry) -> URL?) {
        loadIfNeeded(storageDirectory: storageDirectory)
        liveIDs = Set(entries.map(\.id))
        let before = records.count
        records = records.filter { liveIDs.contains($0.key) }
        if records.count != before { save() }

        let needed: [Item] = entries.compactMap { entry in
            guard let url = imageURL(entry) else { return nil }
            let item = Item(id: entry.id, url: url, stamp: Self.stamp(of: url))
            guard needsReading(item) else { return nil }
            // An edited capture stops matching its old text right away.
            if records.removeValue(forKey: item.id) != nil { save() }
            return item
        }
        guard task == nil else {
            queued = needed
            return
        }
        read(needed)
    }

    func clear() {
        generation += 1
        task?.cancel()
        task = nil
        queued = nil
        pendingCount = 0
        records = [:]
        save()
    }

    private func needsReading(_ item: Item) -> Bool {
        liveIDs.contains(item.id) && records[item.id]?.stamp != item.stamp
    }

    private func loadIfNeeded(storageDirectory: URL) {
        guard !loaded else { return }
        loaded = true
        let url = storageDirectory.appendingPathComponent("text-index.json")
        fileURL = url
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode([UUID: Record].self, from: data) {
            records = stored
        }
    }

    private func read(_ items: [Item]) {
        guard !items.isEmpty else {
            pendingCount = 0
            return
        }
        pendingCount = items.count
        let generation = generation
        task = Task { [weak self] in
            for (index, item) in items.enumerated() {
                // Skip captures deleted since the batch started.
                guard let current = self, current.liveIDs.contains(item.id) else {
                    self?.pendingCount = max(0, (self?.pendingCount ?? 1) - 1)
                    continue
                }
                let text = await Task.detached(priority: .utility) {
                    Self.recognizeText(at: item.url)
                }.value
                guard let self, !Task.isCancelled, self.generation == generation else { return }
                // A failed read is not stored, so it is tried again later;
                // nor is text from an image edited while it was being read.
                if let text, self.liveIDs.contains(item.id), Self.stamp(of: item.url) == item.stamp {
                    self.records[item.id] = Record(text: text, stamp: item.stamp)
                }
                self.pendingCount = max(0, self.pendingCount - 1)
                // Keep progress if the app quits during a long first read.
                if index % 10 == 9 { self.save() }
            }
            guard let self, self.generation == generation else { return }
            self.task = nil
            self.save()
            // Captures that arrived or changed while reading.
            let next = (self.queued ?? []).filter { self.needsReading($0) }
            self.queued = nil
            self.read(next)
        }
    }

    /// True when every word of `query` appears in the capture's text, its
    /// app name or its window title. Case, width and spaces are ignored.
    func matches(_ entry: HistoryEntry, query: String) -> Bool {
        let haystack = Self.normalize(
            [records[entry.id]?.text, entry.sourceAppName, entry.sourceWindowTitle]
                .compactMap { $0 }
                .joined(separator: " ")
        )
        let words = query.split(whereSeparator: \.isWhitespace).map { Self.normalize(String($0)) }
        return !words.isEmpty && words.allSatisfy { haystack.contains($0) }
    }

    private func save() {
        guard let fileURL, let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    nonisolated private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
            .filter { !$0.isWhitespace }
    }

    nonisolated private static func stamp(of url: URL) -> Double {
        let date = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        return date?.timeIntervalSince1970 ?? 0
    }

    /// The text in the image, "" when it has none, nil when it could not be read.
    nonisolated private static func recognizeText(at url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ja-JP", "en-US"]
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image)
        guard (try? handler.perform([request])) != nil else { return nil }
        return (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }
}
