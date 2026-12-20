// Packages/ShareKit/Sources/ShareKit/ShareCoordinator.swift

import Foundation
import Observation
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
    /// Read when each upload starts; when `true` the link is copied right away
    /// instead of after the upload finishes.
    private let copiesLinkWhenUploadStarts: @MainActor () -> Bool
    private var uploadQueue: [UploadRequest] = []
    private var activeUpload: ActiveUpload?
    private var cancelledPendingIDs: Set<UUID> = []
    private var isProcessingQueue = false

    @MainActor
    private final class UploadContinuation {
        private var continuation: CheckedContinuation<URL, Error>?

        init(_ continuation: CheckedContinuation<URL, Error>) {
            self.continuation = continuation
        }

        func resume(returning url: URL) {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(returning: url)
        }

        func resume(throwing error: Error) {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(throwing: error)
        }
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func cancel() {
            lock.withLock { cancelled = true }
        }
    }

    private struct UploadRequest {
        let id: UUID
        let file: URL
        let contentType: String
        let continuation: UploadContinuation
        let cancellationFlag: CancellationFlag
    }

    @MainActor
    private final class ActiveUpload {
        let id: UUID
        let task: Task<URL, Error>
        let cancellationFlag: CancellationFlag
        var wasCancelled = false

        var isCancelled: Bool {
            wasCancelled || cancellationFlag.isCancelled
        }

        init(id: UUID, task: Task<URL, Error>, cancellationFlag: CancellationFlag) {
            self.id = id
            self.task = task
            self.cancellationFlag = cancellationFlag
        }
    }

    public init(destination: ShareDestination, copiesLinkWhenUploadStarts: @escaping @MainActor () -> Bool = { false }) {
        self.destination = destination
        self.copiesLinkWhenUploadStarts = copiesLinkWhenUploadStarts
    }

    /// Uploads `file` and copies its URL to the clipboard.
    ///
    /// - When `copiesLinkWhenUploadStarts` returns `false` (the default), the URL is copied
    ///   only after the upload succeeds; the clipboard is never written on failure or cancellation.
    /// - When `copiesLinkWhenUploadStarts` returns `true`, the precomputed public URL is copied
    ///   as soon as the upload begins (after passing cancellation checks); if the upload later
    ///   fails or is cancelled while in flight, the already-copied clipboard link is not reverted.
    ///   Requests cancelled before starting never write to the clipboard or invoke `destination`.
    ///
    /// Returns the URL on success; throws on failure or cancellation. Updates `state` for observers.
    @discardableResult
    public func upload(file: URL, contentType: String) async throws -> URL {
        try Task.checkCancellation()
        let requestID = UUID()
        let cancellationFlag = CancellationFlag()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancellationFlag.isCancelled || cancelledPendingIDs.remove(requestID) != nil || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                uploadQueue.append(
                    UploadRequest(
                        id: requestID,
                        file: file,
                        contentType: contentType,
                        continuation: UploadContinuation(continuation),
                        cancellationFlag: cancellationFlag
                    )
                )
                guard !isProcessingQueue else { return }
                isProcessingQueue = true
                Task { await processUploadQueue() }
            }
        } onCancel: {
            cancellationFlag.cancel()
            Task { @MainActor [weak self] in
                self?.cancelUpload(id: requestID)
            }
        }
    }

    private func cancelUpload(id: UUID) {
        if let index = uploadQueue.firstIndex(where: { $0.id == id }) {
            let removed = uploadQueue.remove(at: index)
            removed.continuation.resume(throwing: CancellationError())
            return
        }
        if let activeUpload, activeUpload.id == id {
            activeUpload.wasCancelled = true
            activeUpload.task.cancel()
            return
        }
        // Only remember cancellation if the request hasn't been enqueued yet.
        // Because `upload` enqueues synchronously on `@MainActor` before suspending,
        // reaching here for an already-completed request is harmless to ignore once bounded,
        // so we do not leak IDs.
        if !isProcessingQueue {
            cancelledPendingIDs.insert(id)
        }
    }

    private func processUploadQueue() async {
        defer {
            activeUpload = nil
            isProcessingQueue = false
            cancelledPendingIDs.removeAll()
        }

        while !uploadQueue.isEmpty {
            let request = uploadQueue.removeFirst()
            if request.cancellationFlag.isCancelled {
                request.continuation.resume(throwing: CancellationError())
                continue
            }

            let id = IDGenerator.shortID()
            let ext = request.file.pathExtension
            let key = ext.isEmpty ? id : "\(id).\(ext)"
            let copiedEarly = copiesLinkWhenUploadStarts()

            // Re-check synchronous cancellation immediately before mutating state,
            // writing an early link to the clipboard, or starting destination upload.
            if request.cancellationFlag.isCancelled {
                request.continuation.resume(throwing: CancellationError())
                continue
            }

            state = .uploading
            if copiedEarly {
                copyToClipboard(destination.publicURL(for: key))
            }

            let destination = self.destination
            let file = request.file
            let contentType = request.contentType
            let uploadTask = Task<URL, Error> {
                try await destination.upload(
                    file: file,
                    key: key,
                    contentType: contentType
                )
            }
            let active = ActiveUpload(
                id: request.id,
                task: uploadTask,
                cancellationFlag: request.cancellationFlag
            )
            activeUpload = active
            if active.isCancelled {
                active.wasCancelled = true
                uploadTask.cancel()
            }

            do {
                let url = try await uploadTask.value
                activeUpload = nil
                if active.isCancelled {
                    if uploadQueue.isEmpty { state = .idle }
                    request.continuation.resume(throwing: CancellationError())
                    continue
                }
                state = .succeeded(url)
                if !copiedEarly { copyToClipboard(url) }
                request.continuation.resume(returning: url)
            } catch is CancellationError {
                activeUpload = nil
                if uploadQueue.isEmpty { state = .idle }
                request.continuation.resume(throwing: CancellationError())
            } catch let urlError as URLError where urlError.code == .cancelled && active.isCancelled {
                activeUpload = nil
                if uploadQueue.isEmpty { state = .idle }
                request.continuation.resume(throwing: CancellationError())
            } catch let error as ShareError {
                activeUpload = nil
                if active.isCancelled {
                    if uploadQueue.isEmpty { state = .idle }
                    request.continuation.resume(throwing: CancellationError())
                    continue
                }
                state = .failed(error)
                request.continuation.resume(throwing: error)
            } catch {
                activeUpload = nil
                if active.isCancelled {
                    if uploadQueue.isEmpty { state = .idle }
                    request.continuation.resume(throwing: CancellationError())
                    continue
                }
                let mapped = ShareError.unknown(error.localizedDescription)
                state = .failed(mapped)
                request.continuation.resume(throwing: mapped)
            }
        }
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
