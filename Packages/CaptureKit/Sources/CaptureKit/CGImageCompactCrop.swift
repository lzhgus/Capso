import CoreGraphics
import Foundation

/// Compact cropping and cursor compositing utilities for decoupling long-lived
/// screenshots from full-display frozen buffers (e.g., 5K displays) while
/// preserving RGB color space and alpha.
public enum CaptureImageProcessing {
    /// Immutable cursor snapshot captured on the main actor so compositing can
    /// run off the main thread in a single rasterization pass.
    public struct CursorOverlaySnapshot: Sendable, Equatable {
        public let cursorImage: CGImage
        public let drawRect: CGRect

        public init(cursorImage: CGImage, drawRect: CGRect) {
            self.cursorImage = cursorImage
            self.drawRect = drawRect
        }

        /// Computes the cursor draw rectangle in target bitmap pixel coordinates
        /// (bottom-left CGContext origin) given a screen-local cursor point and
        /// selection rectangle.
        public static func make(
            cursorImage: CGImage,
            cursorSize: CGSize,
            hotSpot: CGPoint,
            cursorLocation: CGPoint,
            selectionRect: CGRect,
            targetPixelSize: CGSize
        ) -> CursorOverlaySnapshot? {
            guard targetPixelSize.width > 0,
                  targetPixelSize.height > 0,
                  selectionRect.width > 0,
                  selectionRect.height > 0,
                  selectionRect.contains(cursorLocation) else {
                return nil
            }

            let scaleX = targetPixelSize.width / selectionRect.width
            let scaleY = targetPixelSize.height / selectionRect.height
            let cursorWidth = cursorSize.width * scaleX
            let cursorHeight = cursorSize.height * scaleY
            let pointX = (cursorLocation.x - selectionRect.minX) * scaleX
            let pointY = (cursorLocation.y - selectionRect.minY) * scaleY
            let drawRect = CGRect(
                x: pointX - hotSpot.x * scaleX,
                y: pointY - (cursorSize.height - hotSpot.y) * scaleY,
                width: cursorWidth,
                height: cursorHeight
            )
            return CursorOverlaySnapshot(cursorImage: cursorImage, drawRect: drawRect)
        }
    }

    /// Default threshold under which a cropped subimage is copied into a compact
    /// bitmap buffer to release its reference to the full-screen parent image.
    public static let defaultCompactAreaThreshold: Double = 0.5

    /// Returns whether a cropped region of `cropWidth × cropHeight` pixels
    /// should be copied into a compact buffer given its parent image pixel area.
    public static func shouldCompact(
        cropWidth: Int,
        cropHeight: Int,
        parentPixelArea: Int?,
        areaThreshold: Double = defaultCompactAreaThreshold
    ) -> Bool {
        guard cropWidth > 0, cropHeight > 0 else { return false }
        guard let parentPixelArea, parentPixelArea > 0 else { return true }
        let (cropArea, overflow) = cropWidth.multipliedReportingOverflow(by: cropHeight)
        guard !overflow else { return false }
        return Double(cropArea) < Double(parentPixelArea) * areaThreshold
    }

    /// Crops `parent` to `rect` and decouples the result from `parent` when either:
    /// - `cursorOverlay` is present (performing compact copy + cursor draw in a
    ///   single rasterization pass), or
    /// - the cropped pixel area is smaller than `areaThreshold` of `parent`.
    public static func compactCrop(
        of parent: CGImage,
        to rect: CGRect,
        areaThreshold: Double = defaultCompactAreaThreshold,
        cursorOverlay: CursorOverlaySnapshot? = nil
    ) -> CGImage? {
        guard let cropped = parent.cropping(to: rect) else { return nil }
        let (parentArea, overflow) = parent.width.multipliedReportingOverflow(by: parent.height)
        return compactImageIfNeeded(
            cropped,
            parentPixelArea: overflow ? nil : parentArea,
            areaThreshold: areaThreshold,
            cursorOverlay: cursorOverlay
        )
    }

    /// Decouples an already-cropped `image` from its parent buffer when
    /// `cursorOverlay != nil` or its area is below `areaThreshold` of `parentPixelArea`.
    public static func compactImageIfNeeded(
        _ image: CGImage,
        parentPixelArea: Int?,
        areaThreshold: Double = defaultCompactAreaThreshold,
        cursorOverlay: CursorOverlaySnapshot? = nil
    ) -> CGImage {
        if let cursorOverlay {
            return compactCopy(of: image, cursorOverlay: cursorOverlay) ?? image
        }
        guard shouldCompact(
            cropWidth: image.width,
            cropHeight: image.height,
            parentPixelArea: parentPixelArea,
            areaThreshold: areaThreshold
        ) else {
            return image
        }
        return compactCopy(of: image) ?? image
    }

    /// Composites `cursorOverlay` onto `image` in a single bitmap rasterization
    /// while preserving RGB color space and alpha.
    public static func compositeCursor(
        _ cursorOverlay: CursorOverlaySnapshot,
        onto image: CGImage
    ) -> CGImage {
        compactCopy(of: image, cursorOverlay: cursorOverlay) ?? image
    }

    /// Always renders `image` (and optional `cursorOverlay`) into a fresh,
    /// tightly-sized bitmap `CGImage` that retains no reference to any parent
    /// image's `CGDataProvider`, preserving RGB color space and alpha.
    public static func compactCopy(
        of image: CGImage,
        cursorOverlay: CursorOverlaySnapshot? = nil
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let context = makeCompactContext(width: width, height: height, matching: image) else {
            return nil
        }

        let canvasRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image, in: canvasRect)
        if let cursorOverlay {
            context.draw(cursorOverlay.cursorImage, in: cursorOverlay.drawRect)
        }
        return context.makeImage()
    }

    private static func makeCompactContext(
        width: Int,
        height: Int,
        matching source: CGImage
    ) -> CGContext? {
        let colorSpace = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpaceCreateDeviceRGB()

        let isOpaque: Bool
        switch source.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            isOpaque = true
        case .premultipliedFirst, .premultipliedLast, .first, .last, .alphaOnly:
            isOpaque = false
        @unknown default:
            isOpaque = false
        }

        // Preserve 16-bit float wide-color buffers when present and supported by CGContext.
        if source.bitsPerComponent == 16,
           source.bitmapInfo.contains(.floatComponents) {
            let alphaInfo: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
            let floatInfo = alphaInfo.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
            if let floatContext = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 16,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: floatInfo
            ) {
                return floatContext
            }
        }

        let alphaInfo: CGImageAlphaInfo = isOpaque ? .noneSkipFirst : .premultipliedFirst
        let bitmapInfo = alphaInfo.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
    }
}
