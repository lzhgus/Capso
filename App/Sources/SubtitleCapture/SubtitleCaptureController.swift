import AppKit
import AVFoundation
import CaptureKit
import Observation
import SharedKit

/// Pure state & media controller for subtitle capture (used directly by live
/// screen `LongCaptureOverlay` and hosted inside `SubtitleCaptureWindow` for
/// local video files).
@MainActor
@Observable
final class SubtitleCaptureController {
    enum Mode { case manual, automatic }
    enum Activity { case idle, reading, scanning, choosingFile, exporting }
    enum Output { case done, annotate, copy, png(URL) }

    let session: SubtitleSession
    let player: AVPlayer?
    var onOutput: ((CGImage, Output) throws -> Void)?
    var onClose: (() -> Void)?
    @ObservationIgnored var onRequestCloseWindow: (() -> Void)?
    var mode: Mode = .manual {
        didSet {
            if mode != oldValue, activity == .scanning { stopCapture() }
        }
    }
    private(set) var activity: Activity = .idle
    private(set) var message: String?
    /// Discrete playback state separated from 10Hz `playhead` updates so root
    /// `SubtitleCaptureView` only re-evaluates on play/pause/end transitions.
    private(set) var isPlaying = false
    private(set) var isPlaybackAtEnd = false
    private(set) var playhead: TimeInterval?
    /// Aligned inline discard confirmation state shared by local video window
    /// and live screen subtitle flows.
    var isConfirmingDiscard = false
    @ObservationIgnored var savePanelPresentation = SavePanelPresentation.live
    @ObservationIgnored private(set) var operation: Task<Void, Never>?
    @ObservationIgnored private var timeObserver: Any?

    init(session: SubtitleSession) {
        self.session = session
        let source = session.source
        if let asset = source.videoAsset, let duration = source.duration {
            let item = AVPlayerItem(asset: asset)
            item.forwardPlaybackEndTime = source.videoStart + CMTime(seconds: duration, preferredTimescale: 60_000)
            self.player = AVPlayer(playerItem: item)
        } else {
            self.player = nil
        }
    }

    var canCapture: Bool {
        !isConfirmingDiscard && (activity == .scanning || (activity == .idle && (mode == .manual || !isAtEnd)))
    }

    var isAtEnd: Bool {
        guard let duration = session.source.duration else { return false }
        if isPlaying {
            return isPlaybackAtEnd
        }
        return session.position >= duration
    }

    func capture() {
        guard canCapture else { return }
        if activity == .scanning {
            stopCapture()
        } else if mode == .manual {
            let time = currentPlayerTime
            perform(.reading) { [session] in
                if let time { try await session.syncPlayback(at: time) }
                try await session.append()
            }
        } else {
            let time = stopPlayer()
            perform(.scanning) { [session] in
                try await session.scan(startingAt: time) { strip in
                    try await OCRProcessFallback.recognize(image: strip, detectURLs: false)
                        .map(\.text).joined(separator: "\n")
                }
            }
        }
    }

    func stopCapture() {
        guard activity == .scanning || activity == .reading else { return }
        operation?.cancel()
        operation = nil
        activity = .idle
    }

    func replaceFirstFrame() {
        let time = stopPlayer()
        perform(.reading) { [session] in
            if let time { try await session.syncPlayback(at: time) }
            try await session.replaceFirstFrame()
        }
    }

    func pausePlayback(at time: TimeInterval) {
        stopPlayer()
        perform(.reading) { [session] in try await session.syncPlayback(at: time) }
    }

    func seek(to time: TimeInterval) {
        stopPlayer()
        perform(.reading) { [session] in try await session.seek(to: time) }
    }

    func stepFrame(by direction: Int) {
        let time = currentPlayerTime ?? session.position
        guard activity == .idle, let target = session.source.steppedTime(from: time, by: direction) else { return }
        seek(to: target)
    }

    private var currentPlayerTime: TimeInterval? {
        guard playhead != nil, let player else { return nil }
        let time = (player.currentTime() - session.source.videoStart).seconds
        return time.isFinite ? max(0, time) : playhead
    }

    func togglePlayback() {
        guard let player, activity == .idle, !isConfirmingDiscard else { return }
        if let time = currentPlayerTime {
            pausePlayback(at: time)
            return
        }
        let start = isAtEnd ? 0 : session.position
        isPlaying = true
        isPlaybackAtEnd = session.source.duration.map { start >= $0 } ?? false
        playhead = start
        let offset = session.source.videoStart
        let time = offset + CMTime(seconds: start, preferredTimescale: 60_000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        let interval = CMTime(value: 1, timescale: 10)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, time.seconds.isFinite else { return }
                let next = max(0, (time - offset).seconds)
                self.playhead = next
                let atEnd = self.session.source.duration.map { next >= $0 } ?? false
                if self.isPlaybackAtEnd != atEnd {
                    self.isPlaybackAtEnd = atEnd
                }
            }
        }
        player.play()
    }

    @discardableResult
    private func stopPlayer() -> TimeInterval? {
        let time = currentPlayerTime
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        isPlaying = false
        isPlaybackAtEnd = false
        playhead = nil
        return time
    }

    func savePNG(onPanelChange: @escaping () -> Void = {}) {
        guard activity == .idle, !SavePanelPresentation.isPresenting else { return }
        isConfirmingDiscard = false
        let pausedAt = stopPlayer()
        activity = .choosingFile
        onPanelChange()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = FileNaming.generateFileName(for: .screenshot, format: .png)
        savePanelPresentation.present(panel) { [weak self] url in
            guard let self else { return }
            activity = .idle
            onPanelChange()
            if let url {
                finish(.png(url))
            } else if let pausedAt {
                pausePlayback(at: pausedAt)
            }
        }
    }

    func finish(_ output: Output) {
        guard activity == .idle else { return }
        isConfirmingDiscard = false
        stopPlayer()
        perform(.exporting) { [weak self] in
            guard let self else { return }
            let url: URL? = if case .png(let url) = output { url } else { nil }
            let image = try await session.render(savingPNGTo: url)
            try Task.checkCancellation()
            try onOutput?(image, output)
            closeSessionOrWindow()
        }
    }

    private func perform(_ action: Activity, work: @escaping @MainActor () async throws -> Void) {
        guard activity == .idle else { return }
        message = nil
        activity = action
        operation = Task { [weak self] in
            do {
                try await work()
            } catch {
                guard !Task.isCancelled else { return }
                self?.message = Self.describe(error)
            }
            guard !Task.isCancelled else { return }
            self?.activity = .idle
            self?.operation = nil
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case SubtitleStack.Failure.limitReached:
            String(localized: "Image size limit reached. Save this image or remove some subtitles.")
        case SubtitleStack.Failure.invalidFrame:
            String(localized: "The video size changed. Select the video area again.")
        case SubtitleStack.Failure.renderingFailed:
            String(localized: "Could not create the image. Try removing some subtitles.")
        default:
            error.localizedDescription
        }
    }

    /// Interactive cancel request (shows inline discard confirmation when strips exist).
    func requestCancel() {
        guard activity != .exporting, activity != .choosingFile else { return }
        if isConfirmingDiscard {
            keepEditing()
            return
        }
        if activity == .scanning { stopCapture() }
        if session.stack.strips.isEmpty {
            closeSessionOrWindow()
        } else {
            stopPlayer()
            isConfirmingDiscard = true
        }
    }

    func keepEditing() {
        isConfirmingDiscard = false
    }

    func confirmDiscard() {
        isConfirmingDiscard = false
        closeSessionOrWindow()
    }

    /// Direct programmatic cancel (e.g. after inline confirmation in `LongCaptureModel`).
    func cancel() {
        isConfirmingDiscard = false
        closeSessionOrWindow()
    }

    private func closeSessionOrWindow() {
        if let onRequestCloseWindow {
            onRequestCloseWindow()
        } else {
            endSession()
        }
    }

    func endSession() {
        isConfirmingDiscard = false
        operation?.cancel()
        operation = nil
        stopPlayer()
        onClose?()
        onClose = nil
    }
}
