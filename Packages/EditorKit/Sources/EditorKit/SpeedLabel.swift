import CoreImage
import Foundation

public struct SpeedLabel: Equatable, Sendable {
    let rate: Double
    let opacity: Double
    let onLeft: Bool

    func draw(over frame: CIImage, canvas: CGSize,
              appearance: KeystrokeOverlayAppearance, renderer: KeystrokeOverlayRenderer) -> CIImage {
        let style = KeystrokeOverlayStyle(size: .small, appearance: appearance)
        let text = "▶︎▶︎ " + SpeedEffectPayload(rate: rate).formattedRate
        guard let badge = renderer.badge(text: text, style: style, canvasSize: canvas) else { return frame }
        let margin = KeystrokeOverlayRenderer.margins(canvasSize: canvas)
        let dx = (margin.width / 2).rounded()
        let dy = (margin.height / 2).rounded()
        let x = onLeft ? dx : canvas.width - dx - badge.size.width
        var image = badge.image.transformed(by: .init(translationX: x, y: canvas.height - dy - badge.size.height))
        if opacity < 1 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity)
            ])
        }
        return image.composited(over: frame).cropped(to: frame.extent)
    }
}

/// Look up by source time, but measure the duration and fades in playback seconds.
public struct SpeedLabelTimeline: Sendable {
    private struct Span: Sendable {
        let segment: RecordingEffectSegment
        let start: Double
        let end: Double

        var eligible: Bool {
            guard case .speed(let speed) = segment.payload else { return false }
            return speed.showLabel && speed.clampedRate > 1 && end - start >= 0.6 - 1e-9
        }
    }
    private var spans: [Span] = []
    private var map: TimelineSpeedMap?
    private var onLeft = false

    public init() {}

    init(project: RecordingProject) {
        let segments = project.effectSegments.speedSegments
        guard segments.contains(where: { if case .speed(let s) = $0.payload { s.showLabel } else { false } }) else { return }
        let map = project.speedMap
        self.map = map
        // Reserve the camera corner even while its first frame is still loading.
        onLeft = project.hasVisibleCameraOverlay && project.cameraOverlay.position == .topRight
        spans = segments.map {
            Span(segment: $0, start: map.effectiveTime(forSourceTime: $0.startTime),
                 end: map.effectiveTime(forSourceTime: $0.endTime))
        }
        if !spans.contains(where: { $0.eligible }) { spans = [] }
    }

    public var isEmpty: Bool { spans.isEmpty }

    public func active(at time: Double) -> SpeedLabel? {
        guard let span = spans.last(where: { $0.segment.contains(time) }), span.eligible,
              case .speed(let speed) = span.segment.payload, let map else { return nil }
        let now = map.effectiveTime(forSourceTime: time)
        let alpha = min(1, min(now - span.start, span.end - now) / 0.15)
        return alpha > 0 ? SpeedLabel(rate: speed.clampedRate, opacity: alpha, onLeft: onLeft) : nil
    }
}

extension RecordingProject {
    public var speedLabels: SpeedLabelTimeline { SpeedLabelTimeline(project: self) }
}
