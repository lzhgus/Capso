import AppKit
import AVFoundation
import CaptureKit
import KeyboardShortcuts
import Observation
import SharedKit
import SwiftUI

@MainActor
@Observable
final class SubtitleCaptureWindow: NSObject, NSWindowDelegate {
    enum Mode { case manual, automatic }
    enum Activity { case idle, reading, scanning, choosingFile, exporting }
    enum Output { case done, copy, png(URL) }

    let session: SubtitleSession
    let player: AVPlayer?
    var hasDefaultDestination: () -> Bool = { true }
    var onOutput: ((CGImage, Output) throws -> Void)?
    var onClose: (() -> Void)?
    var mode: Mode = .manual {
        didSet {
            if mode != oldValue {
                if activity == .scanning { pauseScan() }
                updateShortcut()
            }
        }
    }
    private(set) var activity: Activity = .idle
    private(set) var isCompact = false
    private(set) var message: String?
    private(set) var playhead: TimeInterval?
    @ObservationIgnored var savePanelPresentation = SavePanelPresentation.live
    @ObservationIgnored private(set) var operation: Task<Void, Never>?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var panel: NSPanel?
    private var expandedFrame = NSRect.zero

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
        super.init()
    }

    var isLive: Bool { session.source.duration == nil }
    var canCapture: Bool {
        activity == .scanning || (activity == .idle && (mode == .manual || !isAtEnd))
    }

    var isAtEnd: Bool {
        guard let duration = session.source.duration else { return false }
        return (playhead ?? session.position) >= duration
    }

    func show(on screen: NSScreen) {
        if let panel {
            if isCompact { toggleCompact() }
            panel.makeKeyAndOrderFront(nil)
        } else {
            let bounds = screen.visibleFrame
            let size = CGSize(width: min(940, bounds.width - 32), height: min(570, bounds.height - 64))
            let rect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                              width: size.width, height: size.height)
            let panel = NSPanel(contentRect: rect, styleMask: [.titled, .closable, .resizable],
                                backing: .buffered, defer: false)
            panel.title = String(localized: "Subtitle Capture")
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.isFloatingPanel = isLive
            panel.level = isLive ? .floating : .normal
            if isLive { panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary] }
            panel.identifier = DockPresenceController.windowIdentifier
            panel.delegate = self
            panel.contentMinSize = CGSize(width: 760, height: 440)
            panel.contentView = NSHostingView(rootView: SubtitleCaptureView(controller: self))
            self.panel = panel
            updateShortcut()
            panel.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func toggleCompact() {
        guard isLive, let panel else { return }
        if isCompact {
            isCompact = false
            panel.styleMask.insert(.resizable)
            panel.contentMinSize = CGSize(width: 760, height: 440)
            panel.setFrame(panel.constrainFrameRect(expandedFrame, to: panel.screen), display: true)
        } else {
            let bounds = panel.screen?.visibleFrame ?? panel.frame
            expandedFrame = panel.frame
            isCompact = true
            panel.styleMask.remove(.resizable)
            panel.contentMinSize = CGSize(width: 330, height: 48)
            panel.setContentSize(panel.contentMinSize)
            panel.setFrameTopLeftPoint(NSPoint(x: bounds.maxX - 346, y: bounds.maxY - 16))
        }
    }

    private func updateShortcut() {
        guard isLive, panel != nil else { return }
        KeyboardShortcuts.removeHandler(for: .appendSubtitle)
        if mode == .manual {
            KeyboardShortcuts.onKeyDown(for: .appendSubtitle) { [weak self] in
                self?.capture()
            }
        }
    }

    func capture() {
        guard canCapture, panel?.attachedSheet == nil else { return }
        if activity == .scanning {
            pauseScan()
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

    private func pauseScan() {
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
        guard let player, activity == .idle else { return }
        if let time = currentPlayerTime {
            pausePlayback(at: time)
            return
        }
        let start = isAtEnd ? 0 : session.position
        playhead = start
        let offset = session.source.videoStart
        let time = offset + CMTime(seconds: start, preferredTimescale: 60_000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        let interval = CMTime(value: 1, timescale: 10)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.playhead != nil, time.seconds.isFinite else { return }
                self.playhead = max(0, (time - offset).seconds)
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
        playhead = nil
        return time
    }

    func savePNG() {
        guard activity == .idle, !SavePanelPresentation.isPresenting else { return }
        let pausedAt = stopPlayer()
        activity = .choosingFile
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = FileNaming.generateFileName(for: .screenshot, format: .png)
        savePanelPresentation.present(panel) { [weak self] url in
            guard let self else { return }
            activity = .idle
            if let url {
                finish(.png(url))
            } else if let pausedAt {
                pausePlayback(at: pausedAt)
            }
        }
    }

    func finish(_ output: Output) {
        guard activity == .idle else { return }
        if case .done = output, !hasDefaultDestination() {
            savePNG()
            return
        }
        stopPlayer()
        perform(.exporting) { [weak self] in
            guard let self else { return }
            let url: URL? = if case .png(let url) = output { url } else { nil }
            let image = try await session.render(savingPNGTo: url)
            try Task.checkCancellation()
            try onOutput?(image, output)
            panel?.close()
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

    func cancel() { panel?.performClose(nil) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard activity != .exporting, activity != .choosingFile, sender.attachedSheet == nil else { return false }
        if activity == .scanning { pauseScan() }
        guard !session.stack.strips.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Discard this subtitle capture?")
        alert.addButton(withTitle: String(localized: "Keep Editing"))
        alert.addButton(withTitle: String(localized: "Discard"))
        alert.beginSheetModal(for: sender) { response in
            if response == .alertSecondButtonReturn { sender.close() }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        operation?.cancel()
        operation = nil
        stopPlayer()
        if isLive { KeyboardShortcuts.removeHandler(for: .appendSubtitle) }
        panel = nil
        onClose?()
    }
}
