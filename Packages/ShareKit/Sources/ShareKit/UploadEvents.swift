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
        var sent: Int64 = 0
        var total: Int64?
        var time: ContinuousClock.Instant?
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
            state = Sample(sent: sent, total: total, time: now)
            return true
        }
        if publish { progress(UploadProgress(sent: sent, total: total)) }
    }
}

final class UploadDelegate: NSObject, URLSessionTaskDelegate {
    private let events: UploadEvents
    init(_ events: UploadEvents) { self.events = events }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        events.report(sent: totalBytesSent, total: totalBytesExpectedToSend)
    }
}
