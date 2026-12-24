import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import EditorKit

// MARK: - Domain Fixture Builders

func makeTestProject(
    id: UUID = UUID(),
    sourceVideoURL: URL = URL(fileURLWithPath: "/tmp/test.mov"),
    cameraVideoURL: URL? = nil,
    showsCursor: Bool = true,
    cursorScale: Double = 1.0,
    videoDuration: TimeInterval = 10.0,
    videoSize: CGSize = CGSize(width: 1920, height: 1080),
    recordingAreaSize: CGSize? = nil,
    trimRegions: [TrimRegion] = [],
    zoomSegments: [ZoomSegment] = [],
    backgroundStyle: BackgroundStyle = .default,
    markers: [RecordingMarker] = [],
    speedSegments: [SpeedSegment] = [],
    freezeFrameSegments: [FreezeFrameSegment] = [],
    aspectRatio: CanvasAspectRatio = .auto,
    deviceFrame: DeviceFrameStyle = .none,
    cameraOverlay: CameraOverlayStyle = .default,
    normalizeAudio: Bool = false,
    keystrokeOverlay: KeystrokeOverlayStyle = .default,
    captions: [CaptionCue] = [],
    captionStyle: CaptionStyle = .default,
    createdAt: Date = Date()
) -> RecordingProject {
    RecordingProject(
        id: id,
        sourceVideoURL: sourceVideoURL,
        cameraVideoURL: cameraVideoURL,
        showsCursor: showsCursor,
        cursorScale: cursorScale,
        videoDuration: videoDuration,
        videoSize: videoSize,
        recordingAreaSize: recordingAreaSize ?? videoSize,
        trimRegions: trimRegions,
        zoomSegments: zoomSegments,
        backgroundStyle: backgroundStyle,
        markers: markers,
        speedSegments: speedSegments,
        freezeFrameSegments: freezeFrameSegments,
        aspectRatio: aspectRatio,
        deviceFrame: deviceFrame,
        cameraOverlay: cameraOverlay,
        normalizeAudio: normalizeAudio,
        keystrokeOverlay: keystrokeOverlay,
        captions: captions,
        captionStyle: captionStyle,
        createdAt: createdAt
    )
}

func makeAudioTrackMix(_ volumes: [Double]) -> [AudioTrackMix] {
    volumes.enumerated().map { AudioTrackMix(id: $0, label: "", volume: $1, isMuted: $1 == 0) }
}

func expectTrimRegions(
    _ regions: [TrimRegion],
    _ expected: [(Double, Double)],
    tolerance: Double = 1e-6,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(regions.count == expected.count, "Expected \(expected), got \(regions)", sourceLocation: sourceLocation)
    for (region, range) in zip(regions, expected) {
        #expect(abs(region.startTime - range.0) <= tolerance, "\(region) vs \(range)", sourceLocation: sourceLocation)
        #expect(abs(region.endTime - range.1) <= tolerance, "\(region) vs \(range)", sourceLocation: sourceLocation)
    }
}

// MARK: - CIImage & Bitmap Helpers

func makeSolidCIImage(width: Int = 1920, height: Int = 1080, color: CIColor = .red) -> CIImage {
    CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
}

func makeSolidCIImage(size: CGSize, color: CIColor) -> CIImage {
    CIImage(color: color).cropped(to: CGRect(origin: .zero, size: size))
}

func renderCIImageRGBA8(
    _ image: CIImage,
    bounds: CGRect,
    colorSpace: CGColorSpace? = CGColorSpaceCreateDeviceRGB(),
    context: CIContext = CIContext()
) -> [UInt8] {
    let width = Int(bounds.width.rounded(.up))
    let height = Int(bounds.height.rounded(.up))
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    context.render(
        image,
        toBitmap: &bytes,
        rowBytes: width * 4,
        bounds: bounds,
        format: .RGBA8,
        colorSpace: colorSpace
    )
    return bytes
}

func renderCIImageRGBA8(
    _ image: CIImage,
    width: Int,
    height: Int,
    colorSpace: CGColorSpace? = CGColorSpaceCreateDeviceRGB(),
    context: CIContext = CIContext()
) -> [UInt8] {
    renderCIImageRGBA8(
        image,
        bounds: CGRect(x: 0, y: 0, width: width, height: height),
        colorSpace: colorSpace,
        context: context
    )
}

/// Top-down 8-bit RGBA bitmap rendered from a `CIImage`, with explicit coordinate-origin accessors.
struct RenderedBitmap: Equatable {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init(
        _ image: CIImage,
        bounds: CGRect? = nil,
        colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.sRGB),
        context: CIContext = CIContext()
    ) {
        let targetBounds = bounds ?? CGRect(
            x: 0,
            y: 0,
            width: image.extent.width.rounded(),
            height: image.extent.height.rounded()
        )
        let w = Int(targetBounds.width)
        let h = Int(targetBounds.height)
        self.width = w
        self.height = h
        self.bytes = renderCIImageRGBA8(image, bounds: targetBounds, colorSpace: colorSpace, context: context)
    }

    /// RGB channels (`0...255` as `UInt8`) at a CoreImage bottom-left coordinate.
    func rgbBytes(bottomLeftX x: CGFloat, y: CGFloat) -> [UInt8] {
        let offset = ((height - 1 - Int(y)) * width + Int(x)) * 4
        return Array(bytes[offset..<offset + 3])
    }

    /// RGB channels (`0...255` as `Int`) at a CoreImage bottom-left coordinate.
    subscript(bottomLeft x: CGFloat, y: CGFloat) -> [Int] {
        let offset = ((height - 1 - Int(y)) * width + Int(x)) * 4
        return bytes[offset..<offset + 3].map(Int.init)
    }

    func largestDifference(from other: RenderedBitmap) -> Int {
        zip(bytes, other.bytes).map { abs(Int($0) - Int($1)) }.max() ?? 0
    }

    /// Bounding rect (in bottom-left CoreImage coordinates) of pixels matching `condition`.
    func area(where condition: (_ pixel: ArraySlice<UInt8>, _ offset: Int) -> Bool) -> CGRect {
        var rect = CGRect.null
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                guard condition(bytes[offset..<offset + 3], offset) else { continue }
                rect = rect.union(CGRect(x: x, y: height - 1 - y, width: 1, height: 1))
            }
        }
        return rect
    }

    /// Bounding rect (in bottom-left CoreImage coordinates) where RGB channels differ from `other` by > 60.
    func difference(from other: RenderedBitmap) -> CGRect {
        area { pixel, offset in
            zip(pixel, other.bytes[offset..<offset + 3]).contains { abs(Int($0) - Int($1)) > 60 }
        }
    }

    func count(where condition: ([Int]) -> Bool) -> Int {
        stride(from: 0, to: bytes.count, by: 4)
            .filter { condition(bytes[$0..<$0 + 3].map(Int.init)) }
            .count
    }

    /// Top-down `(x, y)` coordinates where `(red, alpha)` satisfies `matches`.
    func topDownPixels(where matches: (_ red: UInt8, _ alpha: UInt8) -> Bool) -> [(x: Int, y: Int)] {
        (0..<width * height)
            .filter { matches(bytes[$0 * 4], bytes[$0 * 4 + 3]) }
            .map { ($0 % width, $0 / width) }
    }
}
