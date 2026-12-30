import Foundation
import Synchronization

public struct UploadProgress: Equatable, Sendable {
    public let sent: Int64
    public let total: Int64

    public var fraction: Double { Double(sent) / Double(total) }
}

/// A destination reports cumulative bytes and, if available, its link before completion.
public final class UploadEvents: Sendable {
    private struct Sample {
        var requestSent = false
        var sent: Int64 = 0
        var total: Int64?
        var time: ContinuousClock.Instant?
    }

    struct Publication: Sendable {
        let cancelled: Bool
        let notify: @MainActor @Sendable () -> Void
        let discard: @Sendable () async -> Void
    }

    let publication = Mutex<Publication?>(nil)

    /// For a destination with an irreversible server-side commit. A late cancel
    /// offers a choice instead of silently discarding a live link.
    public func published(cancellationRequested: Bool,
                          onLateCancel: @escaping @MainActor @Sendable () -> Void,
                          discard: @escaping @Sendable () async -> Void) {
        publication.withLock { $0 = Publication(cancelled: cancellationRequested, notify: onLateCancel, discard: discard) }
    }

    private let sample = Mutex(Sample())
    private let progress: @Sendable (UploadProgress) -> Void
    private let link: @MainActor @Sendable (URL) -> Void

    init(progress: @escaping @Sendable (UploadProgress) -> Void = { _ in },
         link: @escaping @MainActor @Sendable (URL) -> Void = { _ in }) {
        self.progress = progress
        self.link = link
    }

    public func linkReady(_ url: URL) async {
        guard !Task.isCancelled else { return }
        await link(url)
    }

    var requestWasSent: Bool {
        sample.withLock { $0.requestSent }
    }

    func markRequestSent() {
        sample.withLock { $0.requestSent = true }
    }

    var latest: UploadProgress? {
        sample.withLock { state in
            guard let total = state.total else { return nil }
            return UploadProgress(sent: state.sent, total: total)
        }
    }

    public func report(sent: Int64, total: Int64) {
        report(sent: sent, total: total, now: .now)
    }

    // Filter delegate callbacks before scheduling any UI work. A retry may
    // report lower byte counts. Keep the first total and the high-water mark.
    func report(sent: Int64, total: Int64, now: ContinuousClock.Instant) {
        guard total > 0, sent >= 0, sent <= total else { return }
        let publish = sample.withLock { state in
            guard state.total == nil || state.total == total, sent > state.sent else { return false }
            if let time = state.time, sent < total, now - time < .milliseconds(100) { return false }
            state = Sample(requestSent: true, sent: sent, total: total, time: now)
            return true
        }
        if publish { progress(UploadProgress(sent: sent, total: total)) }
    }
}

final class UploadDelegate: NSObject, URLSessionTaskDelegate {
    private let events: UploadEvents
    init(_ events: UploadEvents) { self.events = events }

    // A request can reach the server before the first body progress callback.
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        if metrics.transactionMetrics.contains(where: { $0.requestStartDate != nil }) {
            events.markRequestSent()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend <= 0, totalBytesSent > 0 { events.markRequestSent() }
        events.report(sent: totalBytesSent, total: totalBytesExpectedToSend)
    }
}
