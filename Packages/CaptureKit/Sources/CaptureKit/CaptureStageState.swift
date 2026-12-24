import CoreGraphics

/// Capture modes hosted inside the unified screenshot stage (`Still | Scroll | Subtitles`).
/// Recording remains an independent entry outside the screenshot stage.
public enum CaptureStageMode: String, Equatable, Hashable, CaseIterable, Sendable {
    case still
    case scroll
    case subtitles
}

/// Lifecycle phase of the unified screenshot stage.
public enum CaptureStagePhase: Equatable, Sendable {
    /// Staging / preparation: all three modes can freely resize the selection and switch modes.
    case staging
    /// Live capture in progress (scroll or subtitles). Selection and mode switching are locked.
    case capturing
    /// Terminal state after stage dismissal.
    case closed
}

/// Result of requesting a mode switch on `CaptureStageState`.
public enum CaptureStageModeSwitchDecision: Equatable, Sendable {
    case noop
    case blocked
    case apply(from: CaptureStageMode, to: CaptureStageMode)
}

/// Pure, single-owner state machine for the unified screenshot stage (`Still ↔ Scroll ↔ Subtitles`).
public struct CaptureStageState: Equatable, Sendable {
    public private(set) var mode: CaptureStageMode
    public private(set) var phase: CaptureStagePhase
    /// Screen-local selection rect (bottom-left origin, in points). Shared across all three modes.
    public var selectionRect: CGRect

    public init(
        mode: CaptureStageMode,
        selectionRect: CGRect,
        phase: CaptureStagePhase = .staging
    ) {
        self.mode = mode
        self.selectionRect = selectionRect.standardized
        self.phase = phase
    }

    public var canSwitchMode: Bool {
        phase == .staging
    }

    public var isSelectionResizable: Bool {
        phase == .staging
    }

    public var usesFrozenBackdrop: Bool {
        mode == .still && phase != .closed
    }

    public var isActive: Bool {
        phase != .closed
    }

    /// Evaluates and applies a mode-switch request while in `.staging`.
    @discardableResult
    public mutating func requestModeSwitch(to target: CaptureStageMode) -> CaptureStageModeSwitchDecision {
        guard phase == .staging else { return .blocked }
        guard target != mode else { return .noop }
        let previous = mode
        mode = target
        return .apply(from: previous, to: target)
    }

    /// Updates the shared selection rect while in `.staging`.
    @discardableResult
    public mutating func updateSelectionRect(_ rect: CGRect) -> Bool {
        guard isSelectionResizable else { return false }
        let standardized = rect.standardized
        guard standardized.width >= 2, standardized.height >= 2 else { return false }
        selectionRect = standardized
        return true
    }

    /// Enters `.capturing` for `.scroll` or `.subtitles`.
    @discardableResult
    public mutating func beginCapturing() -> Bool {
        guard phase == .staging, mode != .still else { return false }
        phase = .capturing
        return true
    }

    public mutating func close() {
        phase = .closed
    }
}
