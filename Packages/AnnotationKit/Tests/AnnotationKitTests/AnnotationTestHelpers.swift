import CapsoTestSupport
import CoreGraphics

/// Creates a top-left-origin bitmap `CGContext` pre-filled with opaque white.
func makeFlippedWhiteCanvas(width: Int, height: Int) throws -> CGContext {
    let context = try makeBitmapContext(width: width, height: height)
    context.setFillColor(TestRGBA.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    return context
}
