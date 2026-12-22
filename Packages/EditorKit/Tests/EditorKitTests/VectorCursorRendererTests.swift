import CoreImage
import EffectsKit
import Testing
@testable import EditorKit

@Suite("VectorCursorRenderer")
struct VectorCursorRendererTests {
    /// A rendered sprite with rows from the top.
    private struct Bitmap {
        let width: Int, height: Int
        let bytes: [UInt8]

        init(_ image: CIImage) {
            let (width, height) = (Int(image.extent.width.rounded()), Int(image.extent.height.rounded()))
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            CIContext().render(
                image, toBitmap: &bytes, rowBytes: width * 4,
                bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
            )
            (self.width, self.height, self.bytes) = (width, height, bytes)
        }

        private func pixels(where matches: (_ red: UInt8, _ alpha: UInt8) -> Bool) -> [(x: Int, y: Int)] {
            (0..<width * height).filter { matches(bytes[$0 * 4], bytes[$0 * 4 + 3]) }
                .map { ($0 % width, $0 / width) }
        }

        var body: [(x: Int, y: Int)] { pixels { $0 < 60 && $1 > 240 } }
        var edge: [(x: Int, y: Int)] { pixels { $0 > 220 && $1 > 240 } }
        var clear: [(x: Int, y: Int)] { pixels { $1 == 0 } }
        /// Pixels that aren't just shadow.
        var solid: [(x: Int, y: Int)] { pixels { $1 > 150 } }
    }

    @Test("Every shape has a black body and a white edge, and isn't cut off", arguments: [24, 48, 160] as [CGFloat])
    func shapes(height: CGFloat) {
        let bank = VectorCursorRenderer.makeBank(targetHeight: height)
        for shape in CursorShape.allCases {
            let image = bank.sprite(for: shape).image
            #expect(image.extent.height == height && image.extent.origin == .zero)
            let bitmap = Bitmap(image)
            #expect(!bitmap.body.isEmpty && !bitmap.edge.isEmpty, "\(shape)")
            #expect(bitmap.clear.count > bitmap.width * bitmap.height / 10, "\(shape)")
            #expect(bitmap.solid.allSatisfy {
                $0.x > 0 && $0.y > 0 && $0.x < bitmap.width - 1 && $0.y < bitmap.height - 1
            }, "\(shape) touches the border")
        }
    }

    @Test("Shapes look different from each other")
    func distinct() {
        let bank = VectorCursorRenderer.makeBank(targetHeight: 48)
        let bodies = CursorShape.allCases.map { shape in
            Set(Bitmap(bank.sprite(for: shape).image).body.map { $0.y * 1000 + $0.x })
        }
        for first in bodies.indices {
            for second in bodies.indices where second > first {
                let shared = bodies[first].intersection(bodies[second]).count
                let all = bodies[first].union(bodies[second]).count
                #expect(Double(shared) / Double(all) < 0.75, "\(CursorShape.allCases[first]), \(CursorShape.allCases[second])")
            }
        }
    }

    @Test("Hotspots lie on the tip or the middle of what is drawn")
    func hotspots() throws {
        let bank = VectorCursorRenderer.makeBank(targetHeight: 160)
        for shape in CursorShape.allCases {
            let sprite = bank.sprite(for: shape)
            let bitmap = Bitmap(sprite.image)
            let body = bitmap.body
            let hotspot = (
                x: sprite.hotspot.x * CGFloat(bitmap.width), y: (1 - sprite.hotspot.y) * CGFloat(bitmap.height)
            )
            let left = CGFloat(try #require(body.map(\.x).min())), right = CGFloat(body.map(\.x).max()! + 1)
            let top = CGFloat(body.map(\.y).min()!), bottom = CGFloat(body.map(\.y).max()! + 1)
            switch shape {
            case .arrow:
                #expect(abs(sprite.hotspot.x - 0.14) < 0.01 && abs(sprite.hotspot.y - 0.88) < 0.01)
                #expect(abs(left - hotspot.x) < 2 && abs(top - hotspot.y) < 3, "\(left) \(top) \(hotspot)")
            case .pointingHand:
                let tip = body.filter { $0.y == Int(top) }.map { CGFloat($0.x) + 0.5 }
                #expect(abs(tip.reduce(0, +) / CGFloat(tip.count) - hotspot.x) < 1.5)
                #expect(abs(top - hotspot.y) < 1.5)
            default:
                #expect(sprite.hotspot == CGPoint(x: 0.5, y: 0.5))
                #expect(abs((left + right) / 2 - hotspot.x) < 1.5, "\(shape)")
                #expect(abs((top + bottom) / 2 - hotspot.y) < 1.5, "\(shape)")
            }
        }
    }

    @Test("Sprites grow with the height, which is kept within limits")
    func scaling() {
        let small = VectorCursorRenderer.makeBank(targetHeight: 40)
        let large = VectorCursorRenderer.makeBank(targetHeight: 120)
        for shape in CursorShape.allCases {
            let (a, b) = (small.sprite(for: shape).image, large.sprite(for: shape).image)
            #expect(abs(b.extent.width / a.extent.width - 3) < 0.1)
            let ratio = Double(Bitmap(b).solid.count) / Double(Bitmap(a).solid.count)
            #expect(abs(ratio - 9) < 1, "\(shape) \(ratio)")
        }
        #expect(VectorCursorRenderer.makeBank(targetHeight: -5).targetHeight == 12)
        #expect(VectorCursorRenderer.makeBank(targetHeight: .nan).targetHeight == 12)
        #expect(VectorCursorRenderer.makeBank(targetHeight: 9999).targetHeight == 200)
    }
}
