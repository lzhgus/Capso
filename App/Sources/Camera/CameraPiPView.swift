// App/Sources/Camera/CameraPiPView.swift
import AppKit
import AVFoundation
import Observation
import QuartzCore
import CameraKit
import SharedKit

/// Native AppKit PiP preview view backed by a zero-copy `AVCaptureVideoPreviewLayer`.
/// Handles hardware clipping, border stroke, geometric shadow, horizontal mirroring,
/// loading/stopped placeholder, and pointer hover tracking without SwiftUI rebuilds.
@MainActor
final class CameraPiPView: NSView {
    var onPointerInsideChange: ((Bool) -> Void)?

    private let cameraManager: CameraManager
    private var shape: CameraShape
    private var isMirrored: Bool
    private var usePresentationChrome: Bool

    private let shadowLayer = CALayer()
    private let clipLayer = CALayer()
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let placeholderImageView = NSImageView()
    private var isInvalidated = false
    private var lastAppliedSize: CGSize?
    private var lastAppliedShape: CameraShape?

    init(
        cameraManager: CameraManager,
        shape: CameraShape,
        mirror: Bool,
        usePresentationChrome: Bool,
        frame: NSRect
    ) {
        self.cameraManager = cameraManager
        self.shape = shape
        self.isMirrored = mirror
        self.usePresentationChrome = usePresentationChrome
        self.previewLayer = AVCaptureVideoPreviewLayer(session: cameraManager.captureSession)
        super.init(frame: frame)

        wantsLayer = true
        autoresizingMask = [.width, .height]

        setupLayers()
        setupPlaceholder()
        applyAppearance()
        updateGeometry(for: frame.size)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionDidStartRunning),
            name: AVCaptureSession.didStartRunningNotification,
            object: cameraManager.captureSession
        )

        observeCameraSessionState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// `CameraPiPWindow` is non-key (`canBecomeKey == false`); accepting first
    /// mouse ensures clicks and drags reach `CameraPiPWindow.mouseDown` without
    /// requiring an active or key window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Prevent `isMovableByWindowBackground` from hijacking `mouseDown` before
    /// `CameraPiPWindow` handles resize-handle drags, click-to-present, and drags.
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .activeAlways,
            .inVisibleRect
        ]
        addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        onPointerInsideChange?(true)
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onPointerInsideChange?(false)
        super.mouseExited(with: event)
    }

    override func layout() {
        super.layout()
        updateGeometry(for: bounds.size)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateGeometry(for: newSize)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
    }

    func configure(shape: CameraShape, mirror: Bool, usePresentationChrome: Bool) {
        self.shape = shape
        self.isMirrored = mirror
        self.usePresentationChrome = usePresentationChrome

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyAppearance()
        applyGeometry(for: bounds.size, force: true)
        CATransaction.commit()
    }

    func updateGeometry(for size: CGSize) {
        guard lastAppliedSize != size || lastAppliedShape != shape else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyGeometry(for: size, force: false)
        CATransaction.commit()
    }

    func detachSession() {
        isInvalidated = true
        NotificationCenter.default.removeObserver(self)
        previewLayer.session = nil
    }

    // MARK: - Setup & Layer Updates

    private func setupLayers() {
        guard let rootLayer = layer else { return }
        rootLayer.masksToBounds = false

        shadowLayer.masksToBounds = false
        shadowLayer.shadowColor = NSColor.black.cgColor

        clipLayer.backgroundColor = NSColor.black.cgColor
        clipLayer.masksToBounds = true

        previewLayer.videoGravity = .resizeAspectFill
        previewLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        rootLayer.addSublayer(shadowLayer)
        shadowLayer.addSublayer(clipLayer)
        clipLayer.addSublayer(previewLayer)

        updateBackingScale()
    }

    private func setupPlaceholder() {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 30, weight: .regular)
        placeholderImageView.image = NSImage(
            systemSymbolName: "camera.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(symbolConfig)
        placeholderImageView.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        placeholderImageView.imageScaling = .scaleNone
        placeholderImageView.sizeToFit()
        addSubview(placeholderImageView)
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        shadowLayer.contentsScale = scale
        clipLayer.contentsScale = scale
        previewLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func applyAppearance() {
        clipLayer.borderWidth = usePresentationChrome ? 1.0 : 2.5
        clipLayer.borderColor = NSColor.white.withAlphaComponent(
            usePresentationChrome ? 0.18 : 0.4
        ).cgColor

        // Drop shadow adds depth on rectangular shapes but looks muddy on a circle —
        // skip the shadow for `.circle` to keep it a clean, pure disc.
        if shape == .circle {
            shadowLayer.shadowOpacity = 0
            shadowLayer.shadowRadius = 0
            shadowLayer.shadowOffset = .zero
            shadowLayer.shadowPath = nil
        } else {
            shadowLayer.shadowOpacity = usePresentationChrome ? 0.18 : 0.5
            shadowLayer.shadowRadius = usePresentationChrome ? 4 : 10
            // AppKit non-flipped coordinates have +Y upward, so negative height offsets downward.
            shadowLayer.shadowOffset = CGSize(width: 0, height: usePresentationChrome ? -1 : -4)
        }

        applyMirroring()
    }

    private func applyGeometry(for size: CGSize, force: Bool = false) {
        guard force || lastAppliedSize != size || lastAppliedShape != shape else { return }
        lastAppliedSize = size
        lastAppliedShape = shape

        let rect = CGRect(origin: .zero, size: size)
        shadowLayer.frame = rect
        clipLayer.frame = rect

        let cornerRadius: CGFloat
        if shape == .circle {
            cornerRadius = min(rect.width, rect.height) / 2
            clipLayer.cornerCurve = .circular
        } else {
            cornerRadius = 12
            clipLayer.cornerCurve = .continuous
        }
        clipLayer.cornerRadius = cornerRadius

        // Use bounds + position instead of frame because previewLayer carries a scale transform.
        previewLayer.bounds = rect
        previewLayer.position = CGPoint(x: rect.midX, y: rect.midY)

        if shape == .circle || rect.width <= 0 || rect.height <= 0 {
            shadowLayer.shadowPath = nil
        } else {
            let clampedRadius = min(cornerRadius, rect.width / 2, rect.height / 2)
            shadowLayer.shadowPath = CGPath(
                roundedRect: rect,
                cornerWidth: clampedRadius,
                cornerHeight: clampedRadius,
                transform: nil
            )
        }

        if !placeholderImageView.isHidden {
            layoutPlaceholder(in: rect)
        }
    }

    private func layoutPlaceholder(in rect: CGRect) {
        let iconSize = placeholderImageView.fittingSize
        placeholderImageView.frame = CGRect(
            x: round((rect.width - iconSize.width) / 2),
            y: round((rect.height - iconSize.height) / 2),
            width: iconSize.width,
            height: iconSize.height
        )
    }

    private func applyMirroring() {
        // Normalize hardware connection mirroring so AVFoundation's automatic front-camera
        // mirroring never double-flips or conflicts with `settings.cameraMirror`.
        if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
            if connection.automaticallyAdjustsVideoMirroring {
                connection.automaticallyAdjustsVideoMirroring = false
            }
            if connection.isVideoMirrored {
                connection.isVideoMirrored = false
            }
        }
        previewLayer.transform = isMirrored
            ? CATransform3DMakeScale(-1, 1, 1)
            : CATransform3DIdentity
    }

    private func observeCameraSessionState() {
        guard !isInvalidated else { return }
        let running = withObservationTracking {
            cameraManager.isSessionRunning
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeCameraSessionState()
            }
        }
        updatePreviewVisibility(isSessionRunning: running)
    }

    private func updatePreviewVisibility(isSessionRunning: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isSessionRunning {
            applyMirroring()
        }
        previewLayer.isHidden = !isSessionRunning
        placeholderImageView.isHidden = isSessionRunning
        if !isSessionRunning {
            layoutPlaceholder(in: bounds)
        }
        CATransaction.commit()
    }

    @objc nonisolated private func handleSessionDidStartRunning() {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidated else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.applyMirroring()
            CATransaction.commit()
        }
    }
}
