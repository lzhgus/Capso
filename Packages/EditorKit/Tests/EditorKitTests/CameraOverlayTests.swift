import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import EditorKit

@Suite("Camera overlay layout")
struct CameraOverlayLayoutTests {
    private let canvas = CGSize(width: 1920, height: 1080)

    private func layout(
        _ style: CameraOverlayStyle, aspect: CGFloat = 16.0 / 9.0, zoom: CGFloat = 1, canvas: CGSize? = nil
    ) -> (rect: CGRect, cornerRadius: CGFloat) {
        CameraOverlayLayout.compute(
            canvasSize: canvas ?? self.canvas, cameraAspect: aspect, style: style, zoomScale: zoom
        )
    }

    private func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.001 }

    @Test("Each position keeps the same margin to its corner", arguments: CameraOverlayPosition.allCases, [1.0, 2.0])
    func corners(position: CameraOverlayPosition, zoom: CGFloat) {
        let rect = layout(CameraOverlayStyle(position: position), zoom: zoom).rect
        let margin: CGFloat = 1080 * 0.03
        let isLeft = position == .topLeft || position == .bottomLeft
        let isTop = position == .topLeft || position == .topRight
        #expect(isClose(isLeft ? rect.minX : canvas.width - rect.maxX, margin))
        #expect(isClose(isTop ? canvas.height - rect.maxY : rect.minY, margin))
    }

    @Test("Shapes set the proportions and corners")
    func shapes() {
        let rounded = layout(CameraOverlayStyle(shape: .roundedRect))
        #expect(isClose(rounded.rect.width, 1920 * 0.22))
        #expect(isClose(rounded.rect.width / rounded.rect.height, 16.0 / 9.0))
        #expect(isClose(rounded.cornerRadius, 24))

        let circle = layout(CameraOverlayStyle(shape: .circle))
        #expect(circle.rect.width == circle.rect.height)
        #expect(circle.cornerRadius == circle.rect.width / 2)

        let square = layout(CameraOverlayStyle(shape: .square))
        #expect(square.rect.width == square.rect.height)
        #expect(square.cornerRadius == 0)
    }

    @Test("The corner radius scales with the canvas")
    func radiusScales() {
        let half = layout(CameraOverlayStyle(), canvas: CGSize(width: 960, height: 540))
        #expect(isClose(half.cornerRadius, 12))
    }

    @Test("Extreme proportions and sizes are limited")
    func limits() {
        #expect(isClose({ $0.width / $0.height }(layout(CameraOverlayStyle(), aspect: 10).rect), 2))
        #expect(isClose({ $0.width / $0.height }(layout(CameraOverlayStyle(), aspect: 0.1).rect), 0.5))
        #expect(isClose(layout(CameraOverlayStyle(sizeFraction: 5)).rect.width, 1920 * 0.4))
        #expect(isClose(layout(CameraOverlayStyle(sizeFraction: 0)).rect.width, 1920 * 0.1))
        #expect(CameraOverlayStyle(cornerRadius: 100).clampedCornerRadius == 48)
        #expect(CameraOverlayStyle(cornerRadius: -1).clampedCornerRadius == 0)
    }

    @Test("The camera stays on canvases of any shape", arguments: [
        CGSize(width: 3000, height: 200), CGSize(width: 200, height: 3000), CGSize(width: 30, height: 20),
    ])
    func staysOnCanvas(canvas: CGSize) {
        for shape in CameraOverlayShape.allCases {
            let rect = layout(CameraOverlayStyle(shape: shape, sizeFraction: 0.4), canvas: canvas).rect
            #expect(rect.width > 0 && rect.height > 0)
            #expect(CGRect(origin: .zero, size: canvas).contains(rect), "\(shape) \(rect)")
        }
    }

    @Test("Zooming in shrinks the camera smoothly, down to 78%")
    func shrinkOnZoom() {
        let widths = [0.5, 1, 1.25, 1.5, 1.75, 2, 5].map { layout(CameraOverlayStyle(), zoom: $0).rect.width }
        let full = widths[1]
        #expect(widths[0] == full)
        #expect(isClose(widths[3], full * 0.89))
        #expect(isClose(widths[5], full * 0.78))
        #expect(widths[6] == widths[5])
        #expect(zip(widths[1...5], widths[2...5]).allSatisfy { $0 > $1 })
        #expect(layout(CameraOverlayStyle(shrinkOnZoom: false), zoom: 2).rect.width == full)
    }
}

@Suite("Camera overlay rendering")
struct CameraOverlayRenderingTests {
    private struct Bitmap: Equatable {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        /// RGB at a point measured from the bottom left.
        subscript(x: CGFloat, y: CGFloat) -> [UInt8] {
            let offset = ((height - 1 - Int(y)) * width + Int(x)) * 4
            return Array(bytes[offset..<offset + 3])
        }
    }

    private let size = CGSize(width: 640, height: 360)
    private let green = CIColor(red: 0, green: 1, blue: 0)

    private func solid(_ color: CIColor, _ size: CGSize) -> CIImage {
        CIImage(color: color).cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Red on the left half, blue on the right, away from the origin like a cropped image.
    private var camera: CIImage {
        solid(.red, CGSize(width: 160, height: 180))
            .composited(over: solid(.blue, CGSize(width: 320, height: 180)))
            .transformed(by: CGAffineTransform(translationX: 50, y: 20))
    }

    private func render(
        camera: CIImage?, style: CameraOverlayStyle,
        background: BackgroundStyle = BackgroundStyle(enabled: false), zoom: FrameTransform = .identity
    ) -> (bitmap: Bitmap, canvas: CGSize) {
        let compositor = FrameCompositor(sourceSize: size, backgroundStyle: background, outputScale: 1)
        let image = compositor.compose(
            frame: solid(green, size), zoomTransform: zoom, cursorPosition: nil, cursorImage: nil,
            cameraFrame: camera, cameraOverlay: style
        )
        let canvas = compositor.outputSize
        #expect(image.extent == CGRect(origin: .zero, size: canvas))
        let width = Int(canvas.width), height = Int(canvas.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        CIContext().render(
            image, toBitmap: &bytes, rowBytes: width * 4, bounds: CGRect(origin: .zero, size: canvas),
            format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return (Bitmap(width: width, height: height, bytes: bytes), canvas)
    }

    private func rect(_ style: CameraOverlayStyle, canvas: CGSize, zoom: CGFloat = 1) -> CGRect {
        CameraOverlayLayout.compute(
            canvasSize: canvas, cameraAspect: 16.0 / 9.0, style: style, zoomScale: zoom
        ).rect
    }

    private func isRed(_ c: [UInt8]) -> Bool { c[0] > 200 && c[1] < 60 && c[2] < 60 }
    private func isGreen(_ c: [UInt8]) -> Bool { c[1] > 200 && c[0] < 60 && c[2] < 60 }
    private func isBlue(_ c: [UInt8]) -> Bool { c[2] > 200 && c[0] < 60 && c[1] < 60 }

    @Test("The camera covers its corner and nothing else", arguments: CameraOverlayPosition.allCases)
    func coversItsCorner(position: CameraOverlayPosition) {
        let style = CameraOverlayStyle(position: position, shape: .square, shadowEnabled: false)
        let (bitmap, canvas) = render(camera: solid(.red, CGSize(width: 320, height: 180)), style: style)
        let rect = rect(style, canvas: canvas)
        for y in stride(from: 2.5, to: canvas.height, by: 5) {
            for x in stride(from: 2.5, to: canvas.width, by: 5) {
                let point = CGPoint(x: x, y: y)
                if rect.insetBy(dx: 2, dy: 2).contains(point) {
                    #expect(isRed(bitmap[x, y]), "\(point) \(bitmap[x, y])")
                } else if !rect.insetBy(dx: -2, dy: -2).contains(point) {
                    #expect(isGreen(bitmap[x, y]), "\(point) \(bitmap[x, y])")
                }
            }
        }
    }

    @Test("Mirroring swaps left and right", arguments: CameraOverlayShape.allCases)
    func mirroring(shape: CameraOverlayShape) {
        for mirrored in [false, true] {
            let style = CameraOverlayStyle(shape: shape, mirrored: mirrored)
            let (bitmap, canvas) = render(camera: camera, style: style)
            let rect = rect(style, canvas: canvas)
            let left = bitmap[rect.minX + rect.width * 0.25, rect.midY]
            let right = bitmap[rect.minX + rect.width * 0.75, rect.midY]
            #expect(isRed(mirrored ? right : left) && isBlue(mirrored ? left : right), "\(left) \(right)")
        }
    }

    @Test("A circle is round and a rounded rectangle keeps more of its corners")
    func shapeOutlines() {
        let red = solid(.red, CGSize(width: 320, height: 180))
        func isCovered(_ shape: CameraOverlayShape, atInset fraction: CGFloat) -> Bool {
            let style = CameraOverlayStyle(shape: shape, cornerRadius: 48, shadowEnabled: false)
            let (bitmap, canvas) = render(camera: red, style: style)
            let rect = rect(style, canvas: canvas)
            let inset = min(rect.width, rect.height) * fraction
            return isRed(bitmap[rect.minX + inset, rect.minY + inset])
        }
        // A circle's edge crosses the diagonal at 14.6% of its width.
        #expect(!isCovered(.circle, atInset: 0.12))
        #expect(isCovered(.circle, atInset: 0.18))
        #expect(!isCovered(.roundedRect, atInset: 0.015))
        #expect(isCovered(.roundedRect, atInset: 0.12))
        #expect(isCovered(.square, atInset: 0.015))
    }

    @Test("The shadow darkens the surroundings and fades out")
    func shadow() {
        let style = CameraOverlayStyle(position: .topLeft, shape: .square)
        let (bitmap, canvas) = render(camera: solid(.red, CGSize(width: 320, height: 180)), style: style)
        let rect = rect(style, canvas: canvas)
        #expect((100..<250).contains(Int(bitmap[rect.midX, rect.minY - 3][1])))
        #expect(isGreen(bitmap[canvas.width - 5, 5]))
        #expect(bitmap[canvas.width - 5, 5] == render(camera: nil, style: style).bitmap[canvas.width - 5, 5])
    }

    @Test("A hidden or missing camera leaves every pixel unchanged", arguments: [false, true])
    func hidden(hasBackground: Bool) {
        var background = BackgroundStyle.default
        background.enabled = hasBackground
        let plain = render(camera: nil, style: .default, background: background).bitmap
        let hidden = render(camera: camera, style: CameraOverlayStyle(enabled: false), background: background).bitmap
        #expect(plain == hidden)
        #expect(render(camera: camera, style: .default, background: background).bitmap != plain)
    }

    @Test("The camera sits on the background's padding and isn't zoomed with the recording")
    func overBackground() {
        let background = BackgroundStyle(
            enabled: true, colorType: .solid, solidColor: CodableColor(red: 1, green: 1, blue: 1),
            padding: 80, cornerRadius: 0, shadowEnabled: false
        )
        let style = CameraOverlayStyle(shape: .square, shadowEnabled: false)
        let zoom = FrameTransform(scale: 2, translateX: 0.5, translateY: 0.5)
        let (bitmap, canvas) = render(
            camera: solid(.red, CGSize(width: 320, height: 180)), style: style, background: background, zoom: zoom
        )
        #expect(canvas == CGSize(width: 800, height: 520))
        let rect = rect(style, canvas: canvas, zoom: 2)
        // Reaches into the padding, which is 80 wide.
        #expect(rect.maxX > 720)
        #expect(isRed(bitmap[rect.maxX - 3, rect.minY + 3]))
        #expect(isRed(bitmap[rect.minX + 3, rect.maxY - 3]))
        #expect(bitmap[rect.maxX + 4, rect.minY + 3].allSatisfy { $0 > 250 })
    }
}
