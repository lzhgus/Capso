import AppKit
import os

private let progressLog = Logger(subsystem: "com.awesomemacapps.capso", category: "AgentUpload")

private final class UploadProgressPanel: NSPanel {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            progressLog.notice("Panel pressed, window=\(self.windowNumber, privacy: .public) active=\(NSApp.isActive, privacy: .public)")
        }
        super.sendEvent(event)
    }
}

/// Distinguish a missed hit from a press that didn't send an action.
private final class UploadCancelButton: NSButton {
    override func mouseDown(with event: NSEvent) {
        progressLog.notice("Cancel pressed, window=\(event.windowNumber, privacy: .public) active=\(NSApp.isActive, privacy: .public)")
        super.mouseDown(with: event)
    }
}

/// A transfer outlives the approval and, if necessary, the connection.
@MainActor
final class AgentUploadProgress {
    private(set) var panel: NSPanel?
    private var reveal: Task<Void, Never>?
    private var stop: (() -> Void)?
    private(set) var cancelled = false
    private let bar = NSProgressIndicator()
    private let percent = NSTextField(labelWithString: 0.formatted(.percent))

    func begin(agent: String, delay: Duration = .seconds(1), cancel: @escaping () -> Void) {
        stop = cancel
        reveal = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, stop != nil else { return }
            let panel = makePanel(agent: agent)
            self.panel = panel
            Self.position(panel)
            panel.orderFront(nil)
        }
    }

    // Reuse the approval corner, keeping concurrent transfers individually reachable.
    static func position(_ panel: NSPanel) {
        guard let visible = NSScreen.main?.visibleFrame else { return }
        var point = NSPoint(x: visible.maxX - panel.frame.width - 12, y: visible.maxY - panel.frame.height - 12)
        let occupied = NSApp.windows.filter {
            $0 !== panel && $0.isVisible && (["AgentUploadProgress", "AgentUploadConsent"].contains($0.identifier?.rawValue ?? ""))
        }
        while let other = occupied.first(where: { $0.frame.intersects(NSRect(origin: point, size: panel.frame.size)) }) {
            point.y = other.frame.minY - panel.frame.height - 8
        }
        point.y = max(visible.minY, point.y)
        panel.setFrameOrigin(point)
    }

    func update(_ sent: Int64, _ total: Int64) {
        guard total > 0 else { return }
        let value = min(100, floor(100 * Double(sent) / Double(total)))
        guard value > bar.doubleValue else { return }
        bar.doubleValue = value
        percent.stringValue = (value / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    func finish() {
        reveal?.cancel()
        stop = nil
        panel?.close()
        panel = nil
    }

    @objc private func cancelUpload(_ sender: NSButton) {
        progressLog.notice("Cancel action, window=\(sender.window?.windowNumber ?? 0, privacy: .public) pending=\(self.stop != nil, privacy: .public)")
        guard let stop else { return }
        cancelled = true
        finish()
        stop()
    }

    func makePanel(agent: String) -> NSPanel {
        let panel = UploadProgressPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("AgentUploadProgress")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        let title = String(localized: "Uploading to Capso Cloud for “\(agent)”")
        panel.title = title
        let label = NSTextField(wrappingLabelWithString: title)
        label.font = .boldSystemFont(ofSize: 14)
        label.preferredMaxLayoutWidth = 370
        label.widthAnchor.constraint(equalToConstant: 370).isActive = true
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 100
        bar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        percent.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        percent.alignment = .right
        percent.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let cancel = UploadCancelButton(title: String(localized: "Cancel"), target: self, action: #selector(cancelUpload))
        let controls = NSStackView(views: [bar, percent, cancel])
        let stack = NSStackView(views: [label, controls])
        controls.widthAnchor.constraint(equalTo: label.widthAnchor).isActive = true
        stack.orientation = .vertical
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        panel.contentView = stack
        panel.setContentSize(stack.fittingSize)
        return panel
    }
}
