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

    /// Cancelling the caller cancels its queue slot or the active transfer.
    /// An already copied link stays on the clipboard even if the upload fails.
    @discardableResult
    public func upload(
        file: URL, contentType: String,
        progress: @escaping @MainActor (UploadProgress) -> Void = { _ in }
    ) async throws -> URL {
        try Task.checkCancellation()
        guard !networkPolicy.isOffline else {
            state = .failed(.offline)
            throw ShareError.offline
        }
        let id = UUID()
        try await acquire(id)
        defer { advance() }
        do {
            try Task.checkCancellation()
            state = .uploading
            let name = IDGenerator.shortID()
            let key = file.pathExtension.isEmpty ? name : "\(name).\(file.pathExtension)"
            let early = copiesLinkWhenUploadStarts()
            var copied = false
            var last: Int64 = 0
            let publish: @MainActor @Sendable (UploadProgress) -> Void = { [weak self] value in
                guard self?.active == id, value.sent > last else { return }
                last = value.sent
                progress(value)
            }
            let events = UploadEvents { value in
                Task { @MainActor in publish(value) }
            } link: { [weak self] url in
                guard let self, self.active == id, early, !copied, !Task.isCancelled else { return }
                self.copyToClipboard(url)
                copied = true
            }
            if early, let url = destination.publicURL(for: key) {
                copyToClipboard(url)
                copied = true
            }
            let url = try await destination.upload(file: file, key: key, contentType: contentType, events: events)
            if let value = events.latest { publish(value) }
            // Commit success once, without suspending between this check and publication.
            try Task.checkCancellation()
            state = .succeeded(url)
            if !copied { copyToClipboard(url) }
            return url
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                state = .idle
                throw CancellationError()
            }
            let mapped = error as? ShareError ?? .unknown(error.localizedDescription)
            state = .failed(mapped)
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

    private func copyToClipboard(_ url: URL) {
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        #endif
    }
}
