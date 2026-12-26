import Foundation
import CoreGraphics

/// Value snapshot in top-left pixels of the unstyled, cropped PNG.
public struct CaptureAnnotation: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case arrow, line, rectangle, ellipse, freehand, text, counter, spotlight, loupe, redaction
    }

    public let kind: Kind
    public let bounds: CGRect
    public let start: CGPoint?
    public let end: CGPoint?
    public let text: String?
    public let number: Int?
    public let color: String?

    public init(kind: Kind, bounds: CGRect, start: CGPoint? = nil, end: CGPoint? = nil,
                text: String? = nil, number: Int? = nil, color: String? = nil) {
        self.kind = kind
        self.bounds = bounds
        self.start = start
        self.end = end
        self.text = text
        self.number = number
        self.color = color
    }
}

/// The normal destination uses renderedImage. Only the optional snapshot goes to agent history.
public struct AnnotationExport: Sendable {
    public let renderedImage: CGImage
    public let snapshot: AnnotationSnapshot?

    public init(renderedImage: CGImage, snapshot: AnnotationSnapshot? = nil) {
        self.renderedImage = renderedImage
        self.snapshot = snapshot
    }
}

public struct AnnotationSnapshot: Sendable {
    public let annotatedImage: CGImage
    public let annotations: [CaptureAnnotation]
    public let crop: CGRect?
    public let canvasOffset: CGPoint
    /// In the original source's pixel space, even after rotation or reflection.
    public let hiddenRegions: [CGRect]
    /// Areas to cover opaquely in the agent copy, including magnified redactions.
    public let masks: [CGRect]

    public init(annotatedImage: CGImage, annotations: [CaptureAnnotation], crop: CGRect?,
                canvasOffset: CGPoint, hiddenRegions: [CGRect], masks: [CGRect]) {
        self.annotatedImage = annotatedImage
        self.annotations = annotations
        self.crop = crop
        self.canvasOffset = canvasOffset
        self.hiddenRegions = hiddenRegions
        self.masks = masks
    }
}
