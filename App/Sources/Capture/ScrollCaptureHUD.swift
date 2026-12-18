// App/Sources/Capture/ScrollCaptureHUD.swift
import AppKit
import SwiftUI
import CaptureKit
import SharedKit

/// Persistent overlay shown during scrolling capture.
/// Shows: selection border, live preview on the left, Cancel/Start/Done at the bottom.
@MainActor
final class ScrollCaptureOverlay {
    private var borderWindow: NSPanel?
    private var controlsWindow: NSPanel?
    private var controlsHostingView: NSHostingView<ScrollCaptureControlsView>?
    private var controlsAnchorSelectionRect: NSRect?
    private var controlsVisibleFrame: NSRect?
    private var previewWindow: NSPanel?
    private let viewModel = ScrollCaptureViewModel()
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var globalKeyMonitor: Any?
    nonisolated(unsafe) private var keyEventTap: CFMachPort?
    nonisolated(unsafe) private var keyEventTapRunLoopSource: CFRunLoopSource?

    var controlsFrameForTesting: CGRect? { controlsWindow?.frame }
    var borderFrameForTesting: CGRect? { borderWindow?.frame }
    var borderStrokeRectForTesting: CGRect? {
        (borderWindow?.contentView as? ScrollCaptureBorderView)?.strokeRectForTesting
    }

    var onStart: (() -> Void)?
    var onDone: (() -> Void)?
    var onCancel: (() -> Void)?

    deinit {
        tearDownKeyHandlers()
    }

    func show(selectionRect: CGRect, screen: NSScreen) {
        let screenOrigin = screen.frame.origin
        let screenRect = NSRect(
            x: screenOrigin.x + selectionRect.origin.x,
            y: screenOrigin.y + selectionRect.origin.y,
            width: selectionRect.width,
            height: selectionRect.height
        )

        showBorder(screenRect: screenRect)
        showControls(screenRect: screenRect, screen: screen)
        showPreview(screenRect: screenRect, screen: screen)
        installKeyHandlers()
    }

    func setCapturing(_ capturing: Bool) {
        viewModel.isCapturing = capturing
        updateControlsLayout()
    }

    func updatePreview(image: CGImage, height: Int, frameCount: Int) {
        viewModel.previewImage = NSImage(
            cgImage: image,
            size: NSSize(width: image.width, height: image.height)
        )
        viewModel.currentHeight = height
        viewModel.frameCount = frameCount
    }

    func close() {
        tearDownKeyHandlers()
        borderWindow?.orderOut(nil)
        borderWindow = nil
        controlsWindow?.orderOut(nil)
        controlsWindow = nil
        controlsHostingView = nil
        controlsAnchorSelectionRect = nil
        controlsVisibleFrame = nil
        previewWindow?.orderOut(nil)
        previewWindow = nil
    }

    nonisolated private func tearDownKeyHandlers() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let source = keyEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            keyEventTapRunLoopSource = nil
        }
        if let tap = keyEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            keyEventTap = nil
        }
    }

    private func installKeyHandlers() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }

            switch event.keyCode {
            case 53: // ESC
                self.onCancel?()
                return nil // consume the event
            case 36, 76: // Return, keypad Enter
                self.startCaptureFromKeyboard()
                return nil
            default:
                return event
            }
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return } // ESC
            Task { @MainActor in
                self?.onCancel?()
            }
        }

        installKeyEventTap()
    }

    private func installKeyEventTap() {
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon in
                guard type == .keyDown,
                      let refcon else {
                    return Unmanaged.passUnretained(event)
                }

                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                guard keyCode == 53 || keyCode == 36 || keyCode == 76 else {
                    return Unmanaged.passUnretained(event)
                }

                let overlay = Unmanaged<ScrollCaptureOverlay>.fromOpaque(refcon).takeUnretainedValue()
                Task { @MainActor in
                    if keyCode == 53 {
                        overlay.onCancel?()
                    } else {
                        overlay.startCaptureFromKeyboard()
                    }
                }
                return nil
            },
            userInfo: refcon
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        keyEventTap = tap
        keyEventTapRunLoopSource = source
    }

    private func startCaptureFromKeyboard() {
        guard !viewModel.isCapturing else { return }
        onStart?()
    }

    // MARK: - Border

    private func showBorder(screenRect: NSRect) {
        let layout = ScrollCaptureGeometry.borderLayout(
            selectionRect: screenRect,
            lineWidth: ScrollCaptureBorderView.strokeLineWidth,
            outerMargin: ScrollCaptureBorderView.outerMargin
        )
        let borderRect = layout.windowFrame

        let panel = NSPanel(
            contentRect: borderRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none

        let borderView = ScrollCaptureBorderView(frame: NSRect(origin: .zero, size: borderRect.size))
        panel.contentView = borderView
        panel.displayIfNeeded()

        self.borderWindow = panel
        panel.orderFrontRegardless()
    }

    // MARK: - Controls

    private func makeControlsView() -> ScrollCaptureControlsView {
        ScrollCaptureControlsView(
            viewModel: viewModel,
            onStart: { [weak self] in self?.onStart?() },
            onCancel: { [weak self] in self?.onCancel?() },
            onDone: { [weak self] in self?.onDone?() }
        )
    }

    private func measuredControlsSize(for hostingView: NSHostingView<ScrollCaptureControlsView>) -> CGSize {
        hostingView.layoutSubtreeIfNeeded()
        let fitted = hostingView.fittingSize
        guard fitted.width > 0, fitted.height > 0 else {
            return ScrollCaptureOverlayPlacement.defaultControlsSize
        }
        return CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
    }

    private func showControls(screenRect: NSRect, screen: NSScreen) {
        controlsAnchorSelectionRect = screenRect
        controlsVisibleFrame = screen.visibleFrame

        let initialRect = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: screenRect,
            visibleFrame: screen.visibleFrame
        )

        let panel = NSPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none

        let hostingView = NSHostingView(rootView: makeControlsView())
        hostingView.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hostingView

        let fittedSize = measuredControlsSize(for: hostingView)
        let controlsRect = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: screenRect,
            visibleFrame: screen.visibleFrame,
            controlsSize: fittedSize
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(controlsRect, display: true)
        hostingView.frame = NSRect(origin: .zero, size: controlsRect.size)
        hostingView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.invalidateShadow()
        CATransaction.commit()

        self.controlsHostingView = hostingView
        self.controlsWindow = panel
        panel.orderFrontRegardless()
    }

    private func updateControlsLayout() {
        guard let panel = controlsWindow,
              let hostingView = controlsHostingView,
              let selectionRect = controlsAnchorSelectionRect,
              let visibleFrame = controlsVisibleFrame else {
            return
        }

        hostingView.rootView = makeControlsView()
        let fittedSize = measuredControlsSize(for: hostingView)
        let updatedRect = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selectionRect,
            visibleFrame: visibleFrame,
            controlsSize: fittedSize
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(updatedRect, display: true)
        hostingView.frame = NSRect(origin: .zero, size: updatedRect.size)
        hostingView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.invalidateShadow()
        CATransaction.commit()
    }

    // MARK: - Preview

    private func showPreview(screenRect: NSRect, screen: NSScreen) {
        guard let previewRect = ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: screenRect,
            visibleFrame: screen.visibleFrame
        ) else { return }

        let panel = NSPanel(
            contentRect: previewRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none

        let hostingView = NSHostingView(rootView: ScrollCapturePreviewView(viewModel: viewModel))
        panel.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()

        self.previewWindow = panel
        panel.orderFrontRegardless()
    }
}

// MARK: - Border View

final class ScrollCaptureBorderView: NSView {
    static let strokeLineWidth: CGFloat = 2.5
    static let outerMargin: CGFloat = 0.5

    private let borderLayer = CAShapeLayer()
    private(set) var strokeRectForTesting: CGRect = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.systemBlue.withAlphaComponent(0.8).cgColor
        borderLayer.lineWidth = Self.strokeLineWidth
        borderLayer.lineDashPattern = [6, 4]
        layer?.addSublayer(borderLayer)

        updateBorderPath()

        let dashAnimation = CABasicAnimation(keyPath: "lineDashPhase")
        dashAnimation.fromValue = 0
        dashAnimation.toValue = -10
        dashAnimation.duration = 0.75
        dashAnimation.repeatCount = .infinity
        dashAnimation.isRemovedOnCompletion = false
        borderLayer.add(dashAnimation, forKey: "marchingAnts")
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateBorderPath()
    }

    private func updateBorderPath() {
        let strokeRect = ScrollCaptureGeometry.borderStrokeRect(
            in: bounds,
            lineWidth: Self.strokeLineWidth,
            outerMargin: Self.outerMargin
        )
        strokeRectForTesting = strokeRect
        borderLayer.frame = bounds
        borderLayer.path = CGPath(rect: strokeRect, transform: nil)
    }
}

// MARK: - ViewModel

@MainActor
@Observable
final class ScrollCaptureViewModel {
    var previewImage: NSImage?
    var currentHeight: Int = 0
    var frameCount: Int = 0
    var isCapturing: Bool = false

    var statusText: String {
        if !isCapturing {
            return String(localized: "Click Start, then scroll")
        }
        if frameCount == 0 {
            return String(localized: "Scroll slowly to capture")
        }
        return "\(currentHeight)px · \(frameCount) frames"
    }
}

// MARK: - Controls View

struct ScrollCaptureControlsView: View {
    let viewModel: ScrollCaptureViewModel
    let onStart: () -> Void
    let onCancel: () -> Void
    let onDone: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            controlButton(
                icon: "xmark",
                label: String(localized: "Cancel"),
                color: .white.opacity(0.15),
                action: onCancel
            )

            if viewModel.isCapturing {
                controlButton(
                    icon: "checkmark",
                    label: String(localized: "Done"),
                    color: Color.accentColor,
                    action: onDone
                )
            } else {
                controlButton(
                    icon: "play.fill",
                    label: String(localized: "Start Capture"),
                    color: Color.green,
                    action: onStart
                )
            }
        }
        .padding(8)
        .fixedSize()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .environment(\.colorScheme, .dark)
    }

    private func controlButton(icon: String, label: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(color)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Preview View

struct ScrollCapturePreviewView: View {
    let viewModel: ScrollCaptureViewModel

    var body: some View {
        VStack(spacing: 0) {
            if let image = viewModel.previewImage {
                // Scale-to-fit: show the entire captured image shrunk to fit the panel
                GeometryReader { geo in
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width)
                        .frame(maxHeight: geo.size.height, alignment: .top)
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                    Text(viewModel.statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack {
                Text(viewModel.statusText)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.bar)
        }
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .environment(\.colorScheme, .dark)
    }
}
