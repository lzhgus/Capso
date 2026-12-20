// App/Sources/Recording/KeyPressOverlayWindow.swift
import AppKit
import SharedKit

/// Pure AppKit KeyCastr-style bezel window (no SwiftUI / NSHostingView).
///
/// Lessons from KeyCastr `KCDefaultVisualizerWindow` / `KCDefaultVisualizerBezelView`:
/// - Borderless, high window level, movable by background, clear chrome
/// - Append into the *current* bezel; ⌘/⌃ keystrokes start a new bezel
/// - After `keystrokeDelay` (~0.5s) idle, next key starts a new bezel
/// - Each bezel fades after `fadeDelay` (~2s)
/// - Resize via AppKit frames only (avoids SwiftUI display-cycle crashes)
///
/// Placement is relative to the active **display/area** recording frame so the HUD
/// stays inside the capture. Window-target recording is not supported for this overlay.
@MainActor
final class KeyPressOverlayWindow: NSPanel {
    private let settings: AppSettings
    /// Capture region in AppKit global coordinates (bottom-left origin).
    private let recordingFrame: CGRect
    private var currentBezel: KeyPressBezelView?
    private let margin: CGFloat = KeyPressOverlayPlacement.defaultMargin
    private let bezelSpacing: CGFloat = 10
    private let keystrokeDelay: TimeInterval = 0.5
    private let fadeDelay: TimeInterval = 2.0
    private let fadeDuration: TimeInterval = 0.2
    private let maxBezels = 6
    private let maxCharactersPerLine = 32
    private var isPerformingProgrammaticLayout = false

    private var maxBezelWidth: CGFloat {
        max(120, recordingFrame.width - margin * 2)
    }

    init(settings: AppSettings, recordingFrame: CGRect) {
        self.settings = settings
        self.recordingFrame = recordingFrame
        let size = KeyPressOverlayPlacement.defaultSize
        let origin = KeyPressOverlayPlacement.origin(
            savedOffsetX: settings.keyPressOverlayOffsetX,
            savedOffsetY: settings.keyPressOverlayOffsetY,
            recordingFrame: recordingFrame,
            size: size,
            margin: KeyPressOverlayPlacement.defaultMargin
        )
        let frame = KeyPressOverlayPlacement.clampedFrame(
            NSRect(origin: origin, size: size),
            in: recordingFrame,
            margin: KeyPressOverlayPlacement.defaultMargin
        )

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // KeyCastr uses NSScreenSaverWindowLevel so the HUD sits above almost everything.
        self.level = .screenSaver
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .transient]
        self.isMovableByWindowBackground = true
        self.sharingType = .readWrite
        self.hidesOnDeactivate = false
        self.ignoresMouseEvents = false

        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        self.contentView = root

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMoved),
            name: NSWindow.didMoveNotification,
            object: self
        )
    }

    nonisolated(unsafe) private var persistOffsetWorkItem: DispatchWorkItem?
    private var pendingOffset: (x: Double, y: Double)?

    deinit {
        persistOffsetWorkItem?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    func show() {
        orderFrontRegardless()
    }

    func hideAndClose() {
        flushPendingOffsetIfNeeded()
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        if let subviews = contentView?.subviews {
            for bezel in subviews.compactMap({ $0 as? KeyPressBezelView }) {
                bezel.cancelFade()
            }
        }
        orderOut(nil)
        close()
    }

    /// - Parameters:
    ///   - text: formatted key label
    ///   - isCommand: KeyCastr “command-ish” (⌘/⌃) — forces a new bezel line
    func appendChip(_ text: String, isCommand: Bool = false) {
        // Do not trim with `.whitespaces` — a real space key is shown as "␣",
        // and accidental " " must not be wiped to empty.
        guard !text.isEmpty else { return }

        cancelLineBreak()
        if isCommand {
            abandonCurrentBezel()
        }

        if let currentBezel,
           currentBezel.canAppend(text, maxCharacters: maxCharactersPerLine, maxWidth: maxBezelWidth) {
            currentBezel.append(text, maxWidth: maxBezelWidth)
            currentBezel.scheduleFadeOut(delay: fadeDelay, duration: fadeDuration)
        } else {
            abandonCurrentBezel()
            addNewBezel(text: text)
        }
        scheduleLineBreak()
        layoutBezels()
    }

    // Convenience for older call sites.
    func appendChip(_ text: String) {
        // Heuristic: labels starting with ⌃/⌘ are command-ish.
        let isCommand = text.contains("⌘") || text.contains("⌃")
        appendChip(text, isCommand: isCommand)
    }

    // MARK: - Bezel management (KeyCastr)

    private func addNewBezel(text: String) {
        guard let contentView else { return }
        let bezel = KeyPressBezelView(text: text, maxWidth: maxBezelWidth)
        bezel.onFullyFaded = { [weak self, weak bezel] in
            guard let self, let bezel else { return }
            if self.currentBezel === bezel {
                self.currentBezel = nil
            }
            bezel.removeFromSuperview()
            self.layoutBezels()
        }
        contentView.addSubview(bezel)
        currentBezel = bezel
        bezel.scheduleFadeOut(delay: fadeDelay, duration: fadeDuration)

        // Drop oldest if too many.
        let bezels = contentView.subviews.compactMap { $0 as? KeyPressBezelView }
        if bezels.count > maxBezels {
            for old in bezels.prefix(bezels.count - maxBezels) {
                old.cancelFade()
                old.removeFromSuperview()
            }
        }
    }

    private func abandonCurrentBezel() {
        currentBezel = nil
    }

    private func scheduleLineBreak() {
        perform(#selector(abandonCurrentBezelObjC), with: nil, afterDelay: keystrokeDelay)
    }

    private func cancelLineBreak() {
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(abandonCurrentBezelObjC),
            object: nil
        )
    }

    @objc private func abandonCurrentBezelObjC() {
        abandonCurrentBezel()
    }

    private func layoutBezels() {
        guard let contentView else { return }
        let bezels = contentView.subviews.compactMap { $0 as? KeyPressBezelView }
        guard !bezels.isEmpty else {
            let size = KeyPressOverlayPlacement.defaultSize
            applyClampedFrame(CGRect(origin: frame.origin, size: size))
            return
        }

        var y: CGFloat = 0
        var maxWidth: CGFloat = 80
        // Stack upward from bottom (KeyCastr grows height as bezels stack).
        // Read each bezel's cached `measuredSize` instead of re-measuring every keystroke.
        for bezel in bezels {
            let size = bezel.measuredSize
            let targetFrame = NSRect(x: 0, y: y, width: size.width, height: size.height)
            if bezel.frame != targetFrame {
                bezel.frame = targetFrame
            }
            maxWidth = max(maxWidth, size.width)
            y += size.height + bezelSpacing
        }

        let height = max(40, y - bezelSpacing)
        applyClampedFrame(CGRect(
            x: frame.origin.x,
            y: frame.origin.y,
            width: min(maxWidth, maxBezelWidth),
            height: height
        ))
        let contentBounds = NSRect(origin: .zero, size: self.frame.size)
        if contentView.frame != contentBounds {
            contentView.frame = contentBounds
        }
    }

    private func applyClampedFrame(_ proposed: CGRect) {
        let clamped = KeyPressOverlayPlacement.clampedFrame(
            proposed,
            in: recordingFrame,
            margin: margin
        )
        guard clamped != frame else { return }
        isPerformingProgrammaticLayout = true
        defer { isPerformingProgrammaticLayout = false }
        if clamped.size == frame.size {
            setFrameOrigin(clamped.origin)
        } else {
            setFrame(clamped, display: false)
        }
    }

    @objc private func handleMoved() {
        guard !isPerformingProgrammaticLayout else { return }
        // Hard-clamp after user drag so the HUD cannot leave the capture area.
        let clamped = KeyPressOverlayPlacement.clampedFrame(
            frame,
            in: recordingFrame,
            margin: margin
        )
        if clamped != frame {
            isPerformingProgrammaticLayout = true
            setFrameOrigin(clamped.origin)
            isPerformingProgrammaticLayout = false
        }
        let off = KeyPressOverlayPlacement.offset(
            windowOrigin: clamped.origin,
            recordingFrame: recordingFrame
        )
        pendingOffset = off
        persistOffsetWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flushPendingOffsetIfNeeded()
            }
        }
        persistOffsetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func flushPendingOffsetIfNeeded() {
        persistOffsetWorkItem?.cancel()
        persistOffsetWorkItem = nil
        guard let off = pendingOffset else { return }
        pendingOffset = nil
        settings.keyPressOverlayOffsetX = off.x
        settings.keyPressOverlayOffsetY = off.y
    }
}

// MARK: - Bezel view (KeyCastr KCDefaultVisualizerBezelView simplified)

@MainActor
private final class KeyPressBezelView: NSView {
    var onFullyFaded: (() -> Void)?
    private(set) var measuredSize: NSSize = .zero

    private let label = NSTextField(labelWithString: "")
    nonisolated(unsafe) private var fadeWorkItem: DispatchWorkItem?
    private let paddingH: CGFloat = 14
    private let paddingV: CGFloat = 10

    deinit {
        fadeWorkItem?.cancel()
    }

    init(text: String, maxWidth: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        label.stringValue = text
        label.font = .systemFont(ofSize: 28, weight: .semibold)
        label.textColor = .white
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingHead
        addSubview(label)
        recomputeMeasuredSize(maxWidth: maxWidth)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func canAppend(_ text: String, maxCharacters: Int, maxWidth: CGFloat) -> Bool {
        let current = label.stringValue
        guard current.count + text.count <= maxCharacters else { return false }
        // Leave headroom so appending wraps cleanly onto a new bezel before hitting the capture width.
        let estimatedCharWidth: CGFloat = 18
        let estimatedNextWidth = measuredSize.width + CGFloat(text.count) * estimatedCharWidth
        return estimatedNextWidth <= maxWidth
    }

    func append(_ text: String, maxWidth: CGFloat) {
        label.stringValue += text
        recomputeMeasuredSize(maxWidth: maxWidth)
        needsDisplay = true
    }

    private func recomputeMeasuredSize(maxWidth: CGFloat) {
        label.sizeToFit()
        let fitting = label.fittingSize
        let clampedLabelWidth = min(fitting.width, max(40, maxWidth - paddingH * 2))
        let size = NSSize(
            width: clampedLabelWidth + paddingH * 2,
            height: fitting.height + paddingV * 2
        )
        measuredSize = size
        setFrameSize(size)
        label.frame = NSRect(
            x: paddingH,
            y: paddingV,
            width: clampedLabelWidth,
            height: fitting.height
        )
    }

    func cancelFade() {
        fadeWorkItem?.cancel()
        fadeWorkItem = nil
        onFullyFaded = nil
    }

    func scheduleFadeOut(delay: TimeInterval, duration: TimeInterval) {
        fadeWorkItem?.cancel()
        alphaValue = 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                self.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                self?.onFullyFaded?()
            })
        }
        fadeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
