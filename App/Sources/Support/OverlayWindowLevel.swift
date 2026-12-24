import AppKit

/// Centralized `NSWindow.Level` registry for screenshot stage, recording, and
/// countdown overlays so transitions maintain a single predictable z-order
/// without magic offsets scattered across coordinators.
enum OverlayWindowLevel {
    /// Frozen desktop snapshot windows underneath the active selection / still stage.
    static let freezeBackdrop = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
    /// Initial multi-screen selection overlay (`CaptureOverlayWindow`) and secondary dimmers.
    static let selectionOverlay = NSWindow.Level.screenSaver
    /// Inline annotation canvas, interactive subtitle-band overlay, and recording pre-flight floating chrome.
    static let stageCanvas = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
    /// Selection border and hollow interactive frame (`StageSelectionFrameWindow`).
    static let stageFrame = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
    /// Primary stage controls / toolbar / live long-capture preview drawer.
    static let stageControls = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
    /// Elevated system `NSColorPanel` while opened from the screenshot stage.
    static let stageColorPanel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 4)

    /// Passive recording and countdown border drawn outside the captured region
    /// (strictly above fullscreen `CameraPiPWindow.presentationWindowLevel` at `.statusBar - 1`).
    static let recordingBorder = NSWindow.Level.statusBar
    /// Active recording control bar (`RecordingControlsWindow`).
    static let recordingControls = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    /// Shared countdown HUD (`SelfTimerHUD` and `CountdownWindow`), sitting strictly above
    /// `recordingBorder` and fullscreen `CameraPiPWindow.presentationWindowLevel`.
    static let countdownHUD = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
}

/// Safe ownership helper for elevating and restoring `NSColorPanel.shared` when
/// opened from high-level capture overlays without disturbing an `AnnotationEditorWindow`'s
/// normal-level color panel.
@MainActor
enum ColorPanelLease {
    static var isElevatedForStage: Bool {
        NSColorPanel.sharedColorPanelExists
            && NSColorPanel.shared.isVisible
            && NSColorPanel.shared.level == OverlayWindowLevel.stageColorPanel
    }

    static func dismissIfOwnedByStage() {
        guard NSColorPanel.sharedColorPanelExists else { return }
        let panel = NSColorPanel.shared
        guard panel.level == OverlayWindowLevel.stageColorPanel else { return }
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.close()
        panel.level = .floating
    }
}
