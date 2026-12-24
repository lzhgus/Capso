import AppKit
import CaptureKit
import SharedKit

/// Coordinates unified stage transitions across `Still | Scroll | Subtitles` on a
/// single display while keeping `CaptureStageState` as the single source of truth
/// for active mode, lifecycle phase, and shared screen-local `selectionRect`.
@MainActor
final class CaptureStageController {
    private(set) var state: CaptureStageState
    let screen: NSScreen
    private(set) var sessionToken: UInt64 = 0
    private var transitionTask: Task<Void, Never>?

    var selectionRect: CGRect { state.selectionRect }
    var mode: CaptureStageMode { state.mode }

    init(
        mode: CaptureStageMode,
        selectionRect: CGRect,
        screen: NSScreen
    ) {
        self.state = CaptureStageState(mode: mode, selectionRect: selectionRect)
        self.screen = screen
    }

    @discardableResult
    func updateSelectionRect(_ rect: CGRect) -> Bool {
        state.updateSelectionRect(rect)
    }

    @discardableResult
    func requestModeSwitch(to target: CaptureStageMode) -> CaptureStageModeSwitchDecision {
        state.requestModeSwitch(to: target)
    }

    /// Cancels any in-flight async stage transition or selection-refresh task and
    /// transitions `state` into `.capturing` so stale async completions cannot
    /// cancel or mutate an active capture.
    @discardableResult
    func beginCapturing() -> Bool {
        guard state.phase == .staging, state.mode != .still else { return false }
        _ = nextTransitionToken()
        return state.beginCapturing()
    }

    /// Cancels any in-flight async transition (such as a `withQuickAccessHidden` live
    /// display snapshot) and returns the new token that the caller must verify after `await`.
    func nextTransitionToken() -> UInt64 {
        transitionTask?.cancel()
        transitionTask = nil
        sessionToken &+= 1
        return sessionToken
    }

    func trackTransitionTask(_ task: Task<Void, Never>) {
        transitionTask = task
    }

    func isCurrent(token: UInt64) -> Bool {
        state.isActive && sessionToken == token
    }

    /// Builds a `SubtitleScreenSelection` and compacts its cropped `firstFrame` off
    /// the main actor so neither mode-switching nor live selection resizing stalls the UI.
    nonisolated static func prepareSubtitleSelection(
        rect: CGRect,
        screenSize: CGSize,
        displayImage: CGImage?
    ) async throws -> (selection: SubtitleScreenSelection, compactFirstFrame: CGImage?) {
        let selection = try SubtitleScreenSelection(
            rect: rect,
            screenSize: screenSize,
            frozenImage: displayImage
        )
        guard let firstFrame = selection.firstFrame, let displayImage else {
            return (selection, selection.firstFrame)
        }
        let (parentArea, overflow) = displayImage.width.multipliedReportingOverflow(by: displayImage.height)
        let resolvedParentArea = overflow ? nil : parentArea
        let compact = await Task.detached(priority: .userInitiated) {
            CaptureImageProcessing.compactImageIfNeeded(
                firstFrame,
                parentPixelArea: resolvedParentArea
            )
        }.value
        try Task.checkCancellation()
        return (selection, compact)
    }

    func close() {
        transitionTask?.cancel()
        transitionTask = nil
        sessionToken &+= 1
        state.close()
    }
}
