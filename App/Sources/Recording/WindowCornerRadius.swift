// App/Sources/Recording/WindowCornerRadius.swift
import AppKit
import ScreenCaptureKit

/// How round a window's corners are, measured from the window itself.
///
/// macOS has no API for another app's window corner radius, and on macOS 26
/// it varies (windows with toolbars are rounder). So one image of the window
/// is taken and the transparent corner is measured along its diagonal.
enum WindowCornerRadius {
    /// The radius in points, or nil when the window could not be measured.
    static func measure(windowID: CGWindowID) async -> CGFloat? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.width = max(1, Int(filter.contentRect.width * scale))
        config.height = max(1, Int(filter.contentRect.height * scale))
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        config.backgroundColor = .clear
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
            return nil
        }
        return radius(of: image).map { $0 / max(scale, 1) }
    }

    /// The corner radius in pixels of the opaque shape in `image`, read at its
    /// top-left corner: the first opaque pixel on the diagonal sits
    /// r·(1 − 1/√2) in from the corner.
    static func radius(of image: CGImage) -> CGFloat? {
        let side = min(image.width, image.height, 160)
        guard side > 4,
              let corner = image.cropping(to: CGRect(x: 0, y: 0, width: side, height: side)) else { return nil }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // Row 0 of a bitmap context's buffer is the top of what is drawn.
            context.draw(corner, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        func opaque(_ x: Int, _ y: Int) -> Bool { pixels[(y * side + x) * 4 + 3] >= 128 }
        guard let step = (0..<side).first(where: { opaque($0, $0) }) else { return nil }
        // A window with square corners is opaque from the first pixel.
        if step == 0 { return 0 }
        let radius = CGFloat(step) / (1 - 1 / CGFloat(2).squareRoot())
        // Trust it only if the outline really is a quarter circle of that
        // radius: the edges are solid just past the curve, and the curve is
        // still clear of the edge halfway along it. Translucent margins
        // around square content fail this and fall back to square corners.
        let r = Int(radius.rounded())
        let halfway = r / 2
        guard r + 2 < side,
              opaque(0, r + 2), opaque(r + 2, 0),
              !opaque(0, halfway), !opaque(halfway, 0) else { return nil }
        return radius
    }
}
