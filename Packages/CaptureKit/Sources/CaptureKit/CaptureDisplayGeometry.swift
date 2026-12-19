import CoreGraphics

public enum CaptureDisplayGeometry {
    public static func screenLocalRect(
        fromTopLeftCaptureRect captureRect: CGRect,
        screenHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: captureRect.origin.x,
            y: screenHeight - captureRect.origin.y - captureRect.height,
            width: captureRect.width,
            height: captureRect.height
        )
    }

    public static func displayScale(imageSize: CGSize, screenRect: CGRect) -> CGFloat? {
        guard imageSize.width > 0,
              imageSize.height > 0,
              screenRect.width > 0,
              screenRect.height > 0 else {
            return nil
        }

        return min(screenRect.width / imageSize.width, screenRect.height / imageSize.height)
    }

    public static func presetBadgeY(
        viewHeight: CGFloat,
        badgeHeight: CGFloat,
        safeAreaTopInset: CGFloat
    ) -> CGFloat {
        let topMargin: CGFloat = safeAreaTopInset > 0 ? 64 : 20
        return viewHeight - badgeHeight - safeAreaTopInset - topMargin
    }

    public static func frozenImageCropRect(
        screenLocalRect: CGRect,
        screenSize: CGSize,
        imageSize: CGSize
    ) -> CGRect {
        let standardized = screenLocalRect.standardized
        guard standardized.width > 0,
              standardized.height > 0,
              screenSize.width > 0,
              screenSize.height > 0,
              imageSize.width > 0,
              imageSize.height > 0 else {
            return .null
        }

        let scaleX = imageSize.width / screenSize.width
        let scaleY = imageSize.height / screenSize.height

        func snapNearInteger(_ value: CGFloat) -> CGFloat {
            let rounded = value.rounded()
            return abs(value - rounded) < 1e-6 ? rounded : value
        }

        let rawMinX = snapNearInteger(standardized.minX * scaleX)
        let rawMaxX = snapNearInteger(standardized.maxX * scaleX)
        let rawMinY = snapNearInteger((screenSize.height - standardized.maxY) * scaleY)
        let rawMaxY = snapNearInteger((screenSize.height - standardized.minY) * scaleY)

        return CGRect(
            x: rawMinX,
            y: rawMinY,
            width: rawMaxX - rawMinX,
            height: rawMaxY - rawMinY
        ).integral
    }

    /// Snaps a screen-local selection rect (bottom-left origin, points) to exact
    /// frozen-image pixel boundaries so cropping produces a native `1 / backingScale`
    /// ratio without `.integral` outward expansion or resampling blur.
    public static func pixelAlignedScreenLocalRect(
        _ screenLocalRect: CGRect,
        in screenSize: CGSize,
        imageSize: CGSize
    ) -> CGRect {
        let standardized = screenLocalRect.standardized
        guard standardized.width > 0,
              standardized.height > 0,
              screenSize.width > 0,
              screenSize.height > 0,
              imageSize.width > 0,
              imageSize.height > 0 else {
            return standardized
        }

        let scaleX = imageSize.width / screenSize.width
        let scaleY = imageSize.height / screenSize.height

        let minPxX = min(max(0, (standardized.minX * scaleX).rounded()), max(0, imageSize.width - 1))
        let maxPxX = min(imageSize.width, max(minPxX + 1, (standardized.maxX * scaleX).rounded()))
        let minPxY = min(max(0, (standardized.minY * scaleY).rounded()), max(0, imageSize.height - 1))
        let maxPxY = min(imageSize.height, max(minPxY + 1, (standardized.maxY * scaleY).rounded()))

        return CGRect(
            x: minPxX / scaleX,
            y: minPxY / scaleY,
            width: (maxPxX - minPxX) / scaleX,
            height: (maxPxY - minPxY) / scaleY
        )
    }

    /// Snaps a point-space rect to backing-pixel boundaries when no frozen image is present.
    public static func pixelAlignedRect(
        _ rect: CGRect,
        backingScale: CGFloat,
        in bounds: CGRect? = nil
    ) -> CGRect {
        let standardized = rect.standardized
        guard standardized.width > 0, standardized.height > 0 else { return standardized }
        let scale = backingScale > 0 ? backingScale : 1
        let minX = (standardized.minX * scale).rounded() / scale
        let maxX = max(minX + 1 / scale, (standardized.maxX * scale).rounded() / scale)
        let minY = (standardized.minY * scale).rounded() / scale
        let maxY = max(minY + 1 / scale, (standardized.maxY * scale).rounded() / scale)
        var aligned = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        if let bounds, !bounds.isNull, !bounds.isEmpty {
            let clamped = aligned.intersection(bounds)
            if !clamped.isNull, !clamped.isEmpty {
                aligned = clamped
            }
        }
        return aligned
    }

    /// Computes the image-pixel offset to keep existing annotations anchored to screen content
    /// when a bottom-left selection rect moves from `oldRect` to `newRect`.
    /// `displayScale` is points-per-pixel (`screenRect / imageSize`, e.g. `0.5` on 2x Retina).
    public static func annotationObjectOffset(
        from oldRect: CGRect,
        to newRect: CGRect,
        displayScale: CGFloat
    ) -> CGSize {
        guard displayScale > 0 else { return .zero }
        return CGSize(
            width: (oldRect.minX - newRect.minX) / displayScale,
            height: (newRect.maxY - oldRect.maxY) / displayScale
        )
    }

    /// Computes the exact image-pixel offset directly from top-left frozen-image crop origins,
    /// eliminating cumulative floating-point rounding drift across live drag ticks.
    public static func annotationObjectOffset(
        fromCropOrigin oldOrigin: CGPoint,
        toCropOrigin newOrigin: CGPoint
    ) -> CGSize {
        CGSize(
            width: oldOrigin.x - newOrigin.x,
            height: oldOrigin.y - newOrigin.y
        )
    }

    public static func displayLocalRect(
        fromGlobalTopLeftRect globalRect: CGRect,
        displayBounds: CGRect
    ) -> CGRect {
        guard globalRect.width > 0,
              globalRect.height > 0,
              displayBounds.width > 0,
              displayBounds.height > 0 else {
            return .null
        }

        let localRect = CGRect(
            x: globalRect.origin.x - displayBounds.origin.x,
            y: globalRect.origin.y - displayBounds.origin.y,
            width: globalRect.width,
            height: globalRect.height
        )
        let localBounds = CGRect(origin: .zero, size: displayBounds.size)
        let visibleRect = localRect.intersection(localBounds)
        return visibleRect.isNull || visibleRect.isEmpty ? .null : visibleRect
    }
}
