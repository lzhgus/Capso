import AppKit
import CaptureKit
import Observation

enum LongCapturePendingAction: Equatable {
    case annotate
    case copy
    case savePNG
    case done
}

@MainActor
@Observable
final class LongCaptureModel {
    typealias CaptureMode = CaptureStageMode

    enum Phase: Equatable {
        case ready
        case capturing
        case adjusting(SubtitleBand)
        case confirmingDiscard
        case finishing
        case closed
    }

    let subtitles: SubtitleCaptureController?
    private(set) var phase: Phase = .ready {
        didSet {
            clearActiveActionIfIdle()
            onPresentationChange?()
        }
    }
    private(set) var activeAction: LongCapturePendingAction?
    private(set) var isTransitioning = false
    var canSwitchToSubtitles = true
    var previewVisible = true
    private(set) var previewImage: NSImage?
    private(set) var currentHeight = 0
    private(set) var frameCount = 0

    @ObservationIgnored var onStart: (() -> Void)?
    @ObservationIgnored var onDone: (() -> Void)?
    @ObservationIgnored var onAnnotate: (() -> Void)?
    @ObservationIgnored var onCopy: (() -> Void)?
    @ObservationIgnored var onSavePNG: (() -> Void)?
    @ObservationIgnored var onCancel: (() -> Void)?
    @ObservationIgnored var onSwitchMode: ((CaptureMode) -> Void)?
    @ObservationIgnored var onSelectionChanged: ((CGRect, Bool) -> Void)?
    @ObservationIgnored var onPresentationChange: (() -> Void)?
    @ObservationIgnored var onPreviewVisibilityChanged: ((Bool) -> Void)?

    init(subtitles: SubtitleCaptureController? = nil) {
        self.subtitles = subtitles
    }

    var captureMode: CaptureMode {
        subtitles != nil ? .subtitles : .scroll
    }

    var showsLeadingModeSlot: Bool {
        onSwitchMode != nil && (phase == .ready || phase == .capturing || phase == .finishing)
    }

    var liveStatus: CaptureStageLiveStatus? {
        guard phase == .capturing || phase == .finishing else { return nil }
        if let subtitles {
            if subtitles.mode == .automatic && subtitles.activity != .scanning {
                return CaptureStageLiveStatus(text: String(localized: "Paused"), isPaused: true)
            }
            return CaptureStageLiveStatus(
                text: "\(String(localized: "Subtitles")) · \(subtitles.session.stack.strips.count)"
            )
        }
        let scrolling = String(localized: "Scrolling")
        return CaptureStageLiveStatus(text: frameCount > 0 ? "\(scrolling) · \(frameCount)" : scrolling)
    }

    var canSwitchMode: Bool {
        onSwitchMode != nil && phase == .ready && !isBusy
    }

    var canResizeSelection: Bool {
        phase == .ready && !isBusy
    }

    var editingBand: Bool {
        guard subtitles != nil else { return false }
        switch phase {
        case .ready, .adjusting: return true
        default: return false
        }
    }

    var canUseAppendShortcut: Bool {
        phase == .capturing && subtitles?.mode == .manual && subtitles?.activity == .idle
    }

    var canRetakeFirstFrame: Bool {
        guard let subtitles, phase == .ready || phase == .capturing, !isBusy else { return false }
        return subtitles.activity == .idle && subtitles.session.stack.strips.isEmpty
    }

    var canExportScroll: Bool {
        subtitles == nil && phase == .capturing && frameCount > 0 && !isBusy
    }

    var canExport: Bool {
        if subtitles != nil {
            return (phase == .ready || phase == .capturing) && !isBusy
        }
        return canExportScroll
    }

    var isBusy: Bool {
        if isTransitioning || phase == .finishing { return true }
        switch subtitles?.activity {
        case .choosingFile, .exporting, .reading: return true
        default: return false
        }
    }

    func setTransitioning(_ active: Bool) {
        guard isTransitioning != active else { return }
        isTransitioning = active
        onPresentationChange?()
    }

    var statusText: String {
        if let stack = subtitles?.session.stack {
            return "\(stack.firstFrame.width) × \(stack.height) px"
        }
        if phase == .ready { return String(localized: "Click Start, then scroll") }
        if frameCount == 0 { return String(localized: "Scroll slowly to capture") }
        let frame = String(localized: "Frame \(frameCount)")
        return "\(currentHeight) px · \(frame)"
    }

    func updatePreview(image: CGImage?, height: Int, frameCount: Int) {
        guard phase == .capturing else { return }
        if let image {
            previewImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
        currentHeight = height
        self.frameCount = frameCount
    }

    func togglePreview() {
        previewVisible.toggle()
        onPreviewVisibilityChanged?(previewVisible)
        onPresentationChange?()
    }

    func switchMode(_ mode: CaptureMode) {
        guard canSwitchMode, mode != captureMode else { return }
        onSwitchMode?(mode)
    }

    func start() {
        guard phase == .ready, !isBusy else { return }
        phase = .capturing
        onStart?()
        if let subtitles, subtitles.mode == .automatic {
            subtitles.capture()
        }
    }

    func setMode(_ mode: SubtitleCaptureController.Mode) {
        guard let subtitles, phase == .ready || phase == .capturing, !isBusy, mode != subtitles.mode else { return }
        subtitles.mode = mode
        if phase == .capturing, mode == .automatic { subtitles.capture() }
        onPresentationChange?()
    }

    func adjustBand() {
        guard let subtitles, phase == .capturing, subtitles.activity == .idle else { return }
        phase = .adjusting(subtitles.session.band)
    }

    func resetBand() {
        guard editingBand, let session = subtitles?.session else { return }
        session.band = SubtitleBand(frameHeight: session.stack.firstFrame.height)
    }

    func retakeFirstFrame() {
        guard canRetakeFirstFrame else { return }
        subtitles?.replaceFirstFrame()
    }

    func captureSubtitle() {
        guard phase == .capturing else { return }
        subtitles?.capture()
    }

    func applyBand() {
        guard case .adjusting = phase else { return }
        phase = .capturing
    }

    func isExecuting(_ action: LongCapturePendingAction) -> Bool {
        let isExporting = phase == .finishing || subtitles?.activity == .exporting
        guard isExporting else { return false }
        if let activeAction {
            return activeAction == action
        }
        return action == .done
    }

    func perform(_ action: LongCapturePendingAction) {
        switch action {
        case .annotate:
            annotate()
        case .copy:
            copy()
        case .savePNG:
            savePNG()
        case .done:
            finish()
        }
    }

    func clearActiveActionIfIdle() {
        let isInFlight = phase == .finishing
            || subtitles?.activity == .exporting
            || subtitles?.activity == .choosingFile
        if !isInFlight, activeAction != nil {
            activeAction = nil
        }
    }

    private func finishExport(
        action: LongCapturePendingAction,
        subtitleOutput: SubtitleCaptureController.Output,
        onScroll: (() -> Void)?
    ) {
        activeAction = action
        if let subtitles {
            subtitles.stopCapture()
            subtitles.finish(subtitleOutput)
        } else {
            phase = .finishing
            onScroll?()
        }
        clearActiveActionIfIdle()
    }

    func annotate() {
        guard canExport else { return }
        finishExport(action: .annotate, subtitleOutput: .annotate, onScroll: onAnnotate)
    }

    func copy() {
        guard canExport else { return }
        finishExport(action: .copy, subtitleOutput: .copy, onScroll: onCopy)
    }

    func savePNG() {
        guard canExport else { return }
        activeAction = .savePNG
        if let subtitles {
            subtitles.stopCapture()
            subtitles.savePNG { [weak self] in
                self?.clearActiveActionIfIdle()
                self?.onPresentationChange?()
            }
        } else {
            phase = .finishing
            onSavePNG?()
        }
        clearActiveActionIfIdle()
    }

    func finish() {
        guard phase == .capturing, !isBusy else { return }
        finishExport(action: .done, subtitleOutput: .done, onScroll: onDone)
    }

    func cancel() {
        guard phase != .closed, subtitles?.activity != .choosingFile, subtitles?.activity != .exporting else { return }
        switch phase {
        case .adjusting(let previous):
            subtitles?.session.band = previous
            phase = .capturing
        case .confirmingDiscard:
            phase = .capturing
        default:
            if let subtitles {
                subtitles.stopCapture()
                if subtitles.session.stack.strips.isEmpty {
                    subtitles.cancel()
                } else {
                    phase = .confirmingDiscard
                }
            } else if phase == .capturing && frameCount > 0 {
                phase = .confirmingDiscard
            } else {
                onCancel?()
            }
        }
    }

    func discard() {
        guard phase == .confirmingDiscard else { return }
        if let subtitles {
            subtitles.cancel()
        } else {
            onCancel?()
        }
    }

    func close() {
        activeAction = nil
        isTransitioning = false
        onPresentationChange = nil
        onPreviewVisibilityChanged = nil
        onStart = nil
        onDone = nil
        onAnnotate = nil
        onCopy = nil
        onSavePNG = nil
        onCancel = nil
        onSwitchMode = nil
        onSelectionChanged = nil
        phase = .closed
    }
}
