import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import GRDB
import ImageIO
import SharedKit
import Synchronization

public enum AgentReadError: Error, Equatable {
    case disabled, historyDisabled, notFound, unsupportedMode, beforeActivation
    case editing, unavailable, missingImage, missingAnnotations, invalidFiles, storageFailure
}

public struct AgentCapture: Sendable {
    public let isOriginal: Bool
    public let imageURL: URL
    public let annotations: [CaptureAnnotation]
}

/// Identifies the actual source opened by an editor, not a cached history row.
public struct HistoryEdit: Sendable {
    public let entryID: UUID
    let id = UUID()
    let sourceRevision: UUID?

    public init(entryID: UUID, sourceRevision: UUID? = nil) {
        self.entryID = entryID
        self.sourceRevision = sourceRevision
    }
}

/// A capture opened directly in the editor has no original row. A drag can
/// leave the editor open, so later exports from that source still need the
/// previous masks even though each saved copy is already flattened.
public final class HistoryExportSequence: Sendable {
    private let hidden = Mutex<[CGRect]>([])

    public init() {}

    func accepts(_ snapshot: AnnotationSnapshot) -> Bool {
        hidden.withLock { previous in
            guard HistoryStore.covers(previous, with: snapshot.hiddenRegions) else {
                previous.append(contentsOf: snapshot.hiddenRegions)
                return false
            }
            previous = snapshot.hiddenRegions
            return true
        }
    }
}

private struct AnnotationFile: Codable {
    let version: Int
    let annotations: [CaptureAnnotation]
}

extension HistoryEntry {
    mutating func prepareExport(_ edit: HistoryEdit) {
        let interrupted = restoreState == .editing || restoreState == .unavailable
        restoreState = nil
        if interrupted || editID != edit.id || sourceRevision != edit.sourceRevision {
            agentState = .unavailable
        } else if agentState != .unavailable {
            agentState = .editing
        }
    }

    mutating func beginEditing(_ edit: HistoryEdit) {
        // A stale editor or an interrupted session cannot establish what
        // was concealed by the previous edit.
        restoreState = sourceRevision == edit.sourceRevision ? agentState : .unavailable
        editID = edit.id
        agentState = .editing
    }
}

extension HistoryStore {
    /// Insert exports in a closed state. Even a crash between insert and PNG encoding is safe.
    public func insert(
        _ entry: HistoryEntry, exporting snapshot: AnnotationSnapshot,
        parent: HistoryEdit? = nil, sequence: HistoryExportSequence? = nil
    ) throws {
        let edit = HistoryEdit(entryID: entry.id)
        var pending = entry
        pending.agentState = sequence?.accepts(snapshot) == false ? .unavailable : .editing
        if let parent {
            let source = try dbQueue.read { try HistoryEntry.fetchOne($0, id: parent.entryID) }
            if source?.agentState != .annotated || source?.editID != parent.id || source?.agentEpoch != entry.agentEpoch {
                pending.agentState = .unavailable
            }
        }
        pending.editID = edit.id
        try insert(pending)
        try publish(snapshot, for: edit, flattened: true)
    }

    public func beginEditing(_ edit: HistoryEdit) throws {
        try changeEntry(edit.entryID) { $0.beginEditing(edit) }
    }

    public func closeUnchanged(_ edit: HistoryEdit) throws {
        try changeEntry(edit.entryID) { entry in
            guard entry.editID == edit.id, entry.agentState == .editing,
                  let previous = entry.restoreState else { return }
            entry.agentState = previous
            entry.restoreState = nil
            entry.editID = nil
        }
    }

    /// Commit this transition separately, before any write to capture.png or the sidecars.
    public func prepareExport(_ edit: HistoryEdit) throws {
        try changeEntry(edit.entryID) { $0.prepareExport(edit) }
    }

    /// Called after prepareExport, on the same serial task as any source replacement.
    public func publish(_ snapshot: AnnotationSnapshot, for edit: HistoryEdit, flattened: Bool = false) throws {
        let previous = try dbQueue.read { db in
            guard let entry = try HistoryEntry.fetchOne(db, id: edit.entryID) else { throw AgentReadError.notFound }
            guard entry.editID == edit.id || entry.agentState == .unavailable else {
                throw AgentReadError.unavailable
            }
            return entry
        }
        let folder = entriesDirectory.appendingPathComponent(edit.entryID.uuidString, isDirectory: true)
        let imageURL = folder.appendingPathComponent("annotated.png")
        let annotationsURL = folder.appendingPathComponent("annotations.json")
        let publication = try Self.publication(snapshot, for: previous, flattened: flattened)
        try changeEntry(edit.entryID) { entry in
            guard entry.editID == previous.editID, entry.agentState == previous.agentState,
                  entry.hiddenRegions == previous.hiddenRegions, entry.sourceRevision == previous.sourceRevision
            else { throw AgentReadError.unavailable }
            if let files = publication.files {
                try files.png.write(to: imageURL, options: .atomic)
                try files.json.write(to: annotationsURL, options: .atomic)
            }
            publication.apply(to: &entry)
        }
        // Commit the denial before unlinking either file, even if cleanup fails midway.
        if publication.files == nil {
            var failure: POSIXError?
            for url in [imageURL, annotationsURL] {
                if unlink(url.path) != 0 && errno != ENOENT {
                    failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            if let failure { throw failure }
        }
    }

    struct Publication {
        let hasAnnotations: Bool
        let hasRedactions: Bool
        let hidden: Data
        let files: (png: Data, json: Data, digest: Data)?

        func apply(to entry: inout HistoryEntry) {
            entry.hasAnnotations = hasAnnotations
            entry.hasRedactions = hasRedactions
            entry.hiddenRegions = hidden
            entry.restoreState = nil
            entry.annotationFileName = files == nil ? nil : "annotations.json"
            entry.annotationDigest = files?.digest
            entry.agentState = files == nil ? .unavailable : .annotated
        }
    }

    static func publication(
        _ snapshot: AnnotationSnapshot, for previous: HistoryEntry, flattened: Bool
    ) throws -> Publication {
        // Keep encoding and hashing off the database queue. A rejected export needs no agent copy.
        let files: (png: Data, json: Data, digest: Data)?
        let old = try previous.hiddenRegions.map { try JSONDecoder().decode([CGRect].self, from: $0) } ?? []
        if previous.agentState == .editing, Self.covers(old, with: snapshot.hiddenRegions) {
            let png = try snapshot.agentPNG()
            let json = try JSONEncoder().encode(AnnotationFile(version: 1, annotations: snapshot.annotations))
            files = (png, json, Self.digest(png, json))
        } else {
            files = nil
        }
        let hasRedactions = snapshot.annotations.contains { $0.kind == .redaction }
        let regions: [CGRect]
        if flattened {
            // Only a crop actually removes pixels. Filters and magnified masks may
            // survive anywhere in the finished capture, including added margins.
            // An uncovered prior mask must survive further replacements too.
            let protect = hasRedactions || !snapshot.masks.isEmpty || (files == nil && !old.isEmpty)
            regions = protect ? [CGRect(x: 0, y: 0, width: previous.imageWidth, height: previous.imageHeight)] : []
        } else {
            regions = snapshot.hiddenRegions
        }
        let hidden = try JSONEncoder().encode(regions)
        return Publication(hasAnnotations: !snapshot.annotations.isEmpty, hasRedactions: hasRedactions,
                           hidden: hidden, files: files)
    }

    private func changeEntry(_ id: UUID, _ change: (inout HistoryEntry) throws -> Void) throws {
        try dbQueue.write { db in
            guard var entry = try HistoryEntry.fetchOne(db, id: id) else { throw AgentReadError.notFound }
            try change(&entry)
            try entry.update(db)
        }
    }

    /// Subtract each rectangle from the remaining uncovered fragments. Adjacent
    /// masks can jointly cover an old mask, but a one-pixel gap must fail.
    static func covers(_ old: [CGRect], with regions: [CGRect]) -> Bool {
        old.allSatisfy { original in
            var remaining = [original]
            for mask in regions {
                remaining = remaining.flatMap { rect -> [CGRect] in
                    let cut = rect.intersection(mask)
                    guard !cut.isEmpty else { return [rect] }
                    return [
                        CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
                        CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
                        CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
                        CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height)
                    ].filter { !$0.isEmpty }
                }
                if remaining.isEmpty { return true }
            }
            return remaining.isEmpty
        }
    }

    private static func digest(_ png: Data, _ json: Data) -> Data {
        var hash = SHA256()
        hash.update(data: png)
        hash.update(data: json)
        return Data(hash.finalize())
    }

    public func agentCapture(id: UUID, enabledSince start: Date?) throws(AgentReadError) -> AgentCapture {
        guard let start else { throw .disabled }
        do {
            return try dbQueue.read { db in
                guard let entry = try HistoryEntry.fetchOne(db, id: id) else { throw AgentReadError.notFound }
                guard [.area, .fullscreen, .window].contains(entry.captureMode) else {
                    throw AgentReadError.unsupportedMode
                }
                guard entry.agentEpoch == start.timeIntervalSinceReferenceDate else {
                    throw AgentReadError.beforeActivation
                }
                let folder = entriesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
                switch entry.agentState {
                case .editing: throw AgentReadError.editing
                case .unavailable: throw AgentReadError.unavailable
                case .original:
                    let url = folder.appendingPathComponent("capture.png")
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                          CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
                        throw AgentReadError.missingImage
                    }
                    return AgentCapture(isOriginal: entry.sourceRevision == nil, imageURL: url, annotations: [])
                case .annotated:
                    let url = folder.appendingPathComponent("annotated.png")
                    guard let png = try? Data(contentsOf: url) else { throw AgentReadError.missingImage }
                    guard let json = try? Data(contentsOf: folder.appendingPathComponent("annotations.json")) else {
                        throw AgentReadError.missingAnnotations
                    }
                    guard entry.annotationDigest == Self.digest(png, json),
                          let file = try? JSONDecoder().decode(AnnotationFile.self, from: json),
                          file.version == 1 else { throw AgentReadError.invalidFiles }
                    return AgentCapture(isOriginal: false, imageURL: url, annotations: file.annotations)
                }
            }
        } catch let error as AgentReadError {
            throw error
        } catch {
            throw .storageFailure
        }
    }
}

private extension AnnotationSnapshot {
    /// An agent must not depend on the strength, opacity or success of a visual filter.
    func agentPNG() throws -> Data {
        let image: CGImage
        if masks.isEmpty {
            image = annotatedImage
        } else {
            let width = annotatedImage.width, height = annotatedImage.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw AgentReadError.storageFailure }
            context.draw(annotatedImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(masks)
            guard let masked = context.makeImage() else { throw AgentReadError.storageFailure }
            image = masked
        }
        guard let png = ImageUtilities.pngData(from: image) else { throw AgentReadError.storageFailure }
        return png
    }
}
