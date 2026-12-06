// App/Sources/Recording/RecordingOverlayCapture.swift
import AppKit

/// Recording overlays (controls, border) are hidden from screen capture so
/// they never end up in the video. The hidden `debugCaptureRecordingOverlays`
/// default makes them capturable, only to take screenshots of the overlays
/// themselves while checking their design.
enum RecordingOverlayCapture {
    static var sharingType: NSWindow.SharingType {
        UserDefaults.standard.bool(forKey: "debugCaptureRecordingOverlays") ? .readOnly : .none
    }
}
