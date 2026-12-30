// Packages/ShareKit/Sources/ShareKit/ShareCoordinator.swift

import Foundation
import Observation
import SharedKit
#if canImport(AppKit)
import AppKit
#endif

public enum UploadState: Sendable {
    case idle
    case uploading
    case succeeded(URL)
    case failed(ShareError)
}

@MainActor
@Observable
public final class ShareCoordinator {
    public private(set) var state: UploadState = .idle
    public let destination: ShareDestination
    private let networkPolicy: NetworkPolicy
    @ObservationIgnored var cleanupDelay: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    /// Read when each upload starts; when `true` the link is copied right away
    /// instead of after the upload finishes.
    private let copiesLinkWhenUploadStarts: @MainActor () -> Bool
    @ObservationIgnored private var active: UUID?
    @ObservationIgnored private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    public init(
        destination: ShareDestination,
        networkPolicy: NetworkPolicy = .process,
        copiesLinkWhenUploadStarts: @escaping @MainActor () -> Bool = { false }
    ) {
        self.destination = destination
        self.networkPolicy = networkPolicy
        self.copiesLinkWhenUploadStarts = copiesLinkWhenUploadStarts
    }

    #if canImport(AppKit)
    @ObservationIgnored private lazy var pasteboard = NSPasteboard.general

    convenience init(
        pasteboard: NSPasteboard,
        destination: ShareDestination,
        networkPolicy: NetworkPolicy = .process,
        copiesLinkWhenUploadStarts: @escaping @MainActor () -> Bool = { false }
    ) {
        self.init(destination: destination, networkPolicy: networkPolicy, copiesLinkWhenUploadStarts: copiesLinkWhenUploadStarts)
        self.pasteboard = pasteboard
    }
    #endif

    /// Cancelling the caller cancels its queue slot or the active transfer.
    /// An already copied link stays on the clipboard even if the upload fails.
    @discardableResult
    public func upload(
        file: URL, contentType: String,
        progress: @escaping @MainActor (UploadProgress) -> Void = { _ in }
    ) async throws -> URL {
        try await upload(file: file, contentType: contentType, progress: progress, commit: { _ in })
    }

    /// Commit synchronously after the last cancellation check. Throw before
    /// publishing any local changes to reject the result and remove this upload.
    @discardableResult
    public func upload(
        file: URL, contentType: String,
        progress: @escaping @MainActor (UploadProgress) -> Void,
        commit: @MainActor (URL) throws -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        guard !networkPolicy.isOffline else {
            state = .failed(.offline)
            throw ShareError.offline
        }
        let id = UUID()
        try await acquire(id)
        defer { advance() }
        let name = IDGenerator.shortID()
        let key = file.pathExtension.isEmpty ? name : "\(name).\(file.pathExtension)"
        let early = copiesLinkWhenUploadStarts()
        var acknowledged = false
        var copiedAt: Int?
        var last: Int64 = 0
        let publish: @MainActor @Sendable (UploadProgress) -> Void = { [weak self] value in
            guard self?.active == id, value.sent > last else { return }
            last = value.sent
            progress(value)
        }
        let copyEarly: @MainActor @Sendable (URL) -> Void = { [weak self] url in
            guard let self, self.active == id, early, copiedAt == nil, !Task.isCancelled else { return }
            copiedAt = self.copyToClipboard(url)
        }
        let events = UploadEvents(progress: { value in
            Task { @MainActor in publish(value) }
        }, link: copyEarly)
        do {
            try Task.checkCancellation()
            state = .uploading
            if early, let url = destination.publicURL(for: key) {
                copyEarly(url)
            }
            let url = try await destination.upload(file: file, key: key, contentType: contentType, events: events)
            acknowledged = true
            events.markRequestSent()
            if let value = events.latest { publish(value) }
            // Commit success once, without suspending between this check and publication.
            let publication = events.publication.withLock { $0 }
            if let receipt = publication, receipt.cancelled || Task.isCancelled {
                #if canImport(AppKit)
                if let copiedAt, pasteboard.changeCount == copiedAt { pasteboard.clearContents() }
                #endif
                receipt.notify()
                // History persistence is best effort here. Never erase a published
                // file in response to a cancellation after the point of no return.
                try? commit(url)
                state = .succeeded(url)
                return url
            }
            if publication == nil { try Task.checkCancellation() }
            try commit(url)
            state = .succeeded(url)
            if copiedAt == nil { copyToClipboard(url) }
            return url
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            if cancelled || acknowledged {
                #if canImport(AppKit)
                if let copiedAt, pasteboard.changeCount == copiedAt {
                    pasteboard.clearContents()
                }
                #endif
                // Wait for the upload to unwind before deleting its generated key.
                // Cleanup must not hold the queue slot or inherit cancellation.
                if let receipt = events.publication.withLock({ $0 }) {
                    Task.detached(priority: .utility) { await receipt.discard() }
                } else if events.requestWasSent {
                    Task.detached(priority: .utility) { [destination, cleanupDelay, acknowledged] in
                        try? await destination.delete(key: key)
                        // Disconnecting can hide a late server commit, even after a successful
                        // delete. Follow-ups are best effort and cannot survive process exit.
                        guard !acknowledged else { return }
                        for delay in [Duration.seconds(5), .seconds(25)] {
                            do { try await cleanupDelay(delay) } catch { return }
                            try? await destination.delete(key: key)
                        }
                    }
                }
                if cancelled {
                    state = .idle
                    throw CancellationError()
                }
            }
            let mapped = error as? ShareError ?? .unknown(error.localizedDescription)
            state = .failed(mapped)
            if acknowledged { throw error }
            throw mapped
        }
    }

    // Only suspend the caller while queued. Once admitted it owns the URLSession
    // request, so cancellation reaches both file hashing and the network task.
    private func acquire(_ id: UUID) async throws {
        guard active != nil else { active = id; return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in
                guard let index = self.waiting.firstIndex(where: { $0.id == id }) else { return }
                self.waiting.remove(at: index).continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func advance() {
        guard !waiting.isEmpty else { active = nil; return }
        let next = waiting.removeFirst()
        active = next.id
        next.continuation.resume()
    }

    public func reset() {
        state = .idle
    }

    @discardableResult
    private func copyToClipboard(_ url: URL) -> Int? {
        #if canImport(AppKit)
        let board = pasteboard
        let change = board.clearContents()
        return board.setString(url.absoluteString, forType: .string) ? change : nil
        #else
        return nil
        #endif
    }
}
