import Foundation
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// Core screenshot capture engine wrapping ScreenCaptureKit.
public enum ScreenCaptureManager {

    // MARK: - Fullscreen Capture

    public static func captureFullscreen(
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        showsCursor: Bool = false
    ) async throws -> CaptureResult {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? content.displays.first else {
            throw CaptureError.noDisplayFound
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        // Use the display's actual point-to-pixel scale rather than hardcoding
        // @2x — otherwise a non-Retina external monitor gets captured at 2x its
        // native resolution (blurry upscale), and if Apple ever ships a @3x
        // display we silently under-sample.
        let scaleFactor = CGFloat(filter.pointPixelScale)
        config.width = Int(CGFloat(display.width) * scaleFactor)
        config.height = Int(CGFloat(display.height) * scaleFactor)
        config.captureResolution = .best
        config.showsCursor = showsCursor

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return CaptureResult(
            image: image,
            mode: .fullscreen,
            captureRect: display.frame,
            displayID: display.displayID
        )
    }

    // MARK: - Window Capture

    public struct WindowCaptureBundle: Sendable {
        public let result: CaptureResult
        public let desktopBackground: CGImage?

        public init(result: CaptureResult, desktopBackground: CGImage?) {
            self.result = result
            self.desktopBackground = desktopBackground
        }
    }

    /// Default padding around a captured window for frosted-glass desktop
    /// backdrop compositing: 4% of the shorter pixel side (minimum 30) plus
    /// 20px shadow blur headroom.
    public static func defaultFrostedBackdropPadding(pixelSize: CGSize) -> CGFloat {
        let shorter = min(pixelSize.width, pixelSize.height)
        return max(30, shorter * 0.04) + 20
    }

    static func desktopBackdropCropRect(
        windowFrame: CGRect,
        displayFrame: CGRect,
        padding: CGFloat
    ) -> CGRect {
        let cropRect = CGRect(
            x: windowFrame.origin.x - displayFrame.origin.x - padding,
            y: windowFrame.origin.y - displayFrame.origin.y - padding,
            width: windowFrame.width + padding * 2,
            height: windowFrame.height + padding * 2
        )
        let displayBounds = CGRect(x: 0, y: 0, width: displayFrame.width, height: displayFrame.height)
        return cropRect.intersection(displayBounds)
    }

    /// Capture a window and (optionally) the desktop behind it using a single
    /// `SCShareableContent` snapshot. When `captureDesktopBackground` is true,
    /// both `SCScreenshotManager.captureImage` calls run concurrently.
    public static func captureWindowWithDesktopBackground(
        windowID: CGWindowID,
        includeShadow: Bool = false,
        showsCursor: Bool = false,
        captureDesktopBackground: Bool,
        desktopPadding: (@Sendable (_ pixelSize: CGSize) -> CGFloat)? = nil
    ) async throws -> WindowCaptureBundle {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let (scWindow, display) = try resolveWindowAndDisplay(windowID: windowID, in: content)

        let (windowFilter, windowConfig) = try makeWindowCaptureFilterAndConfig(
            scWindow: scWindow,
            display: display,
            includeShadow: includeShadow,
            showsCursor: showsCursor
        )

        let image: CGImage
        let desktopBackground: CGImage?

        if captureDesktopBackground {
            let pixelSize = CGSize(width: windowConfig.width, height: windowConfig.height)
            let padding = desktopPadding?(pixelSize) ?? defaultFrostedBackdropPadding(pixelSize: pixelSize)
            let (bgFilter, bgConfig) = try makeDesktopBehindWindowFilterAndConfig(
                scWindow: scWindow,
                display: display,
                padding: padding
            )

            async let capturedWindow = SCScreenshotManager.captureImage(
                contentFilter: windowFilter,
                configuration: windowConfig
            )
            async let capturedBackground = SCScreenshotManager.captureImage(
                contentFilter: bgFilter,
                configuration: bgConfig
            )

            let (windowImage, backgroundImage) = try await (capturedWindow, capturedBackground)
            image = windowImage
            desktopBackground = backgroundImage
        } else {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: windowFilter,
                configuration: windowConfig
            )
            desktopBackground = nil
        }

        let result = CaptureResult(
            image: image,
            mode: .window,
            captureRect: scWindow.frame,
            windowName: scWindow.title,
            appName: scWindow.owningApplication?.applicationName,
            appBundleIdentifier: scWindow.owningApplication?.bundleIdentifier,
            displayID: display.displayID
        )
        return WindowCaptureBundle(result: result, desktopBackground: desktopBackground)
    }

    public static func captureWindow(
        windowID: CGWindowID,
        includeShadow: Bool = true,
        showsCursor: Bool = false
    ) async throws -> CaptureResult {
        try await captureWindowWithDesktopBackground(
            windowID: windowID,
            includeShadow: includeShadow,
            showsCursor: showsCursor,
            captureDesktopBackground: false
        ).result
    }

    private static func resolveWindowAndDisplay(
        windowID: CGWindowID,
        in content: SCShareableContent
    ) throws -> (SCWindow, SCDisplay) {
        guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
            throw CaptureError.windowNotFound(windowID)
        }

        // Find which display this window is on (needed for displayID metadata
        // and for the no-shadow display-based capture path).
        let windowCenter = CGPoint(x: scWindow.frame.midX, y: scWindow.frame.midY)
        guard let display = content.displays.first(where: { $0.frame.contains(windowCenter) })
            ?? content.displays.first else {
            throw CaptureError.noDisplayFound
        }

        return (scWindow, display)
    }

    private static func makeWindowCaptureFilterAndConfig(
        scWindow: SCWindow,
        display: SCDisplay,
        includeShadow: Bool,
        showsCursor: Bool
    ) throws -> (SCContentFilter, SCStreamConfiguration) {
        let filter: SCContentFilter
        let config = SCStreamConfiguration()
        config.captureResolution = .best
        config.showsCursor = showsCursor

        if includeShadow {
            // Desktop-independent window filter: ScreenCaptureKit renders the
            // window with its shadow on a transparent background. The filter's
            // contentRect automatically includes the shadow bounds.
            filter = SCContentFilter(desktopIndependentWindow: scWindow)
            config.ignoreShadowsSingleWindow = false
            let scaleFactor = CGFloat(filter.pointPixelScale)
            config.width = Int(filter.contentRect.width * scaleFactor)
            config.height = Int(filter.contentRect.height * scaleFactor)
        } else {
            // Display-based capture including only this window, cropped to the
            // window frame. This avoids the shadow and renders GPU content
            // in-place on the display (no distortion).
            filter = SCContentFilter(display: display, including: [scWindow])

            // `config.sourceRect` must be in the content filter's LOCAL
            // coordinate space — relative to the display's top-left at (0,0).
            var localRect = CGRect(
                x: scWindow.frame.origin.x - display.frame.origin.x,
                y: scWindow.frame.origin.y - display.frame.origin.y,
                width: scWindow.frame.width,
                height: scWindow.frame.height
            )
            let displayBounds = CGRect(x: 0, y: 0, width: display.frame.width, height: display.frame.height)
            localRect = localRect.intersection(displayBounds)
            guard !localRect.isEmpty else {
                throw CaptureError.captureFailed(String(localized: "Window is not visible on the target display"))
            }
            config.sourceRect = localRect
            let scaleFactor = CGFloat(filter.pointPixelScale)
            config.width = Int(localRect.width * scaleFactor)
            config.height = Int(localRect.height * scaleFactor)
        }

        return (filter, config)
    }

    private static func makeDesktopBehindWindowFilterAndConfig(
        scWindow: SCWindow,
        display: SCDisplay,
        padding: CGFloat
    ) throws -> (SCContentFilter, SCStreamConfiguration) {
        // Capture the entire display EXCLUDING the target window.
        let filter = SCContentFilter(display: display, excludingWindows: [scWindow])
        let config = SCStreamConfiguration()
        config.captureResolution = .best
        config.showsCursor = false

        // Crop to the window area + padding, in display-local coordinates.
        let cropRect = desktopBackdropCropRect(
            windowFrame: scWindow.frame,
            displayFrame: display.frame,
            padding: padding
        )
        guard !cropRect.isEmpty else {
            throw CaptureError.captureFailed(String(localized: "Window background is not visible"))
        }

        config.sourceRect = cropRect
        let scaleFactor = CGFloat(filter.pointPixelScale)
        config.width = Int(cropRect.width * scaleFactor)
        config.height = Int(cropRect.height * scaleFactor)
        return (filter, config)
    }

    // MARK: - Multi-Window Capture

    /// Capture multiple windows and composite them onto a transparent canvas at
    /// their screen positions. `windowIDs` should be front-to-back (index 0 =
    /// frontmost) so overlapping windows stack correctly.
    ///
    /// Uses desktop-independent capture with shadows stripped so each layer
    /// keeps the WindowServer alpha silhouette (rounded corners). The
    /// display-based `includeShadow: false` path is intentionally avoided —
    /// it bakes an opaque rectangle and leaves white/jagged corner fringes.
    public static func captureWindows(
        windowIDs: [CGWindowID],
        showsCursor: Bool = false
    ) async throws -> CaptureResult {
        guard !windowIDs.isEmpty else {
            throw CaptureError.captureFailed(String(localized: "No windows selected"))
        }

        // Fetch shareable content once for all windows (O(1) IPC instead of O(N))
        // and index windows by ID in O(M).
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let windowsByID = Dictionary(
            content.windows.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        struct ResolvedWindow {
            let index: Int
            let window: SCWindow
            let displayID: CGDirectDisplayID
        }

        var resolved: [ResolvedWindow] = []
        resolved.reserveCapacity(windowIDs.count)
        for (index, windowID) in windowIDs.enumerated() {
            guard let scWindow = windowsByID[windowID] else {
                throw CaptureError.windowNotFound(windowID)
            }
            let windowCenter = CGPoint(x: scWindow.frame.midX, y: scWindow.frame.midY)
            guard let display = content.displays.first(where: { $0.frame.contains(windowCenter) })
                ?? content.displays.first else {
                throw CaptureError.noDisplayFound
            }
            resolved.append(ResolvedWindow(index: index, window: scWindow, displayID: display.displayID))
        }

        // Capture windows concurrently while preserving front-to-back z-order.
        var orderedLayers = [MultiWindowCompositor.Layer?](repeating: nil, count: resolved.count)
        try await withThrowingTaskGroup(of: (Int, MultiWindowCompositor.Layer).self) { group in
            for item in resolved {
                let scWindow = item.window
                let idx = item.index
                group.addTask {
                    let layer = try await captureWindowForMultiComposite(
                        scWindow: scWindow,
                        showsCursor: showsCursor
                    )
                    return (idx, layer)
                }
            }
            for try await (idx, layer) in group {
                orderedLayers[idx] = layer
            }
        }

        let layers = orderedLayers.compactMap { $0 }
        let displayID = resolved.last?.displayID ?? CGMainDisplayID()

        guard let union = MultiWindowCompositor.unionBounds(of: layers.map(\.frame)),
              let image = MultiWindowCompositor.composite(layers: layers) else {
            throw CaptureError.captureFailed(String(localized: "Failed to composite selected windows"))
        }

        return CaptureResult(
            image: image,
            mode: .window,
            captureRect: union,
            windowName: "\(windowIDs.count) windows",
            appName: nil,
            appBundleIdentifier: nil,
            displayID: displayID
        )
    }

    /// Single-window capture tuned for multi-window compositing: transparent
    /// backdrop, real window alpha, no drop shadow (so frames stay aligned to
    /// `SCWindow.frame` for layout).
    private static func captureWindowForMultiComposite(
        scWindow: SCWindow,
        showsCursor: Bool
    ) async throws -> MultiWindowCompositor.Layer {
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.captureResolution = .best
        config.showsCursor = showsCursor
        // Keep the WindowServer alpha mask (rounded corners) but drop the
        // shadow so the bitmap lines up with `scWindow.frame` for compositing.
        config.ignoreShadowsSingleWindow = true
        // Size to the window frame (not contentRect) so the bitmap aspect
        // matches layout and we avoid stretch-induced edge fringe.
        let scaleFactor = CGFloat(filter.pointPixelScale)
        config.width = max(1, Int((scWindow.frame.width * scaleFactor).rounded()))
        config.height = max(1, Int((scWindow.frame.height * scaleFactor).rounded()))

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return MultiWindowCompositor.Layer(image: image, frame: scWindow.frame)
    }

    // MARK: - Desktop Background Capture (for window shadow compositing)

    /// Capture the desktop behind a window (excluding the window itself),
    /// cropped to the window area with extra padding for the shadow region.
    public static func captureDesktopBehindWindow(
        windowID: CGWindowID,
        padding: CGFloat
    ) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let (scWindow, display) = try resolveWindowAndDisplay(windowID: windowID, in: content)
        let (filter, config) = try makeDesktopBehindWindowFilterAndConfig(
            scWindow: scWindow,
            display: display,
            padding: padding
        )

        return try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
    }

    // MARK: - Area Capture

    public static func captureArea(
        rect: CGRect,
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        showsCursor: Bool = false
    ) async throws -> CaptureResult {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.noDisplayFound
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.captureResolution = .best
        config.showsCursor = showsCursor
        config.sourceRect = rect
        let scaleFactor = CGFloat(filter.pointPixelScale)
        config.width = max(1, Int((rect.width * scaleFactor).rounded()))
        config.height = max(1, Int((rect.height * scaleFactor).rounded()))

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return CaptureResult(
            image: image,
            mode: .area,
            captureRect: rect,
            displayID: displayID
        )
    }
}

// MARK: - Errors

public enum CaptureError: Error, LocalizedError {
    case noDisplayFound
    case windowNotFound(CGWindowID)
    case capturePermissionDenied
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noDisplayFound:
            return String(localized: "No display found for capture.")
        case .windowNotFound(let id):
            return String(localized: "Window with ID \(String(id)) not found.")
        case .capturePermissionDenied:
            return String(localized: "Screen recording permission is required.")
        case .captureFailed(let reason):
            return String(localized: "Capture failed: \(reason)")
        }
    }
}
