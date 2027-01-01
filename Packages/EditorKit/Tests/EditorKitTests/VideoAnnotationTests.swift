import CoreImage
import Foundation
import Testing
@testable import EditorKit

struct VideoAnnotationTests {
    // Saved by 726c9ef using RecordingProject.save, including the original indentation.
    static let original = Data(#"""
{
  "audioTracks" : [

  ],
  "backgroundStyle" : {
    "aspectRatio" : "auto",
    "colorType" : "solid",
    "cornerRadius" : 12,
    "enabled" : false,
    "gradientAngle" : 135,
    "gradientFrom" : {
      "alpha" : 1,
      "blue" : 0,
      "green" : 0,
      "red" : 0
    },
    "gradientTo" : {
      "alpha" : 1,
      "blue" : 0.2,
      "green" : 0.2,
      "red" : 0.2
    },
    "padding" : 20,
    "shadowEnabled" : true,
    "shadowOpacity" : 0.5,
    "shadowRadius" : 15,
    "solidColor" : {
      "alpha" : 1,
      "blue" : 0.2,
      "green" : 0.2,
      "red" : 0.2
    }
  },
  "cameraOverlay" : {
    "cornerRadius" : 24,
    "enabled" : true,
    "mirrored" : true,
    "position" : "bottomRight",
    "shadowEnabled" : true,
    "shape" : "roundedRect",
    "shrinkOnZoom" : true,
    "sizeFraction" : 0.22
  },
  "captionStyle" : {
    "appearance" : "pill",
    "enabled" : true,
    "position" : "bottom",
    "size" : "medium"
  },
  "captions" : [

  ],
  "createdAt" : "1970-01-01T00:00:00Z",
  "cursorScale" : 1,
  "cursorSmoothing" : {
    "damping" : 56,
    "enabled" : true,
    "mass" : 1,
    "stiffness" : 800
  },
  "effectSegments" : [
    {
      "endTime" : 5,
      "id" : "FC87FCD2-D9F9-49BE-96D4-6B7B382E0832",
      "payload" : {
        "payload" : {
          "muteAudio" : false,
          "rate" : 2
        },
        "type" : "speed"
      },
      "source" : "manual",
      "startTime" : 1
    }
  ],
  "hidesIdleCursor" : true,
  "id" : "00000000-0000-0000-0000-000000000001",
  "keystrokeOverlay" : {
    "appearance" : "dark",
    "enabled" : true,
    "position" : "bottomCenter",
    "shortcutsOnly" : false,
    "size" : "medium"
  },
  "motionBlur" : "off",
  "normalizeAudio" : false,
  "recordingAreaHeight" : 240,
  "recordingAreaWidth" : 320,
  "showsCursor" : true,
  "sourceVideoURL" : "file:\/\/\/demo.mov",
  "trimRegions" : [

  ],
  "videoDuration" : 10,
  "videoSizeHeight" : 240,
  "videoSizeWidth" : 320,
  "zoomSegments" : [

  ]
}
"""#.utf8)

    private struct LegacyProject: Decodable {
        let id: UUID
        let sourceVideoURL: URL
        let videoDuration, videoSizeWidth, videoSizeHeight, recordingAreaWidth, recordingAreaHeight: Double
        let trimRegions: [TrimRegion]
        let zoomSegments: [ZoomSegment]
        let effectSegments: [RecordingEffectSegment]
        let backgroundStyle: BackgroundStyle
        let cursorSmoothing: CursorSmoothingConfig
        let captions: [CaptionCue]
        let keystrokeOverlay: LegacyKeys
        let createdAt: Date

        struct LegacyKeys: Decodable {
            let enabled, shortcutsOnly: Bool
            let position: KeystrokeOverlayPosition
            let size: KeystrokeOverlaySize
            let appearance: KeystrokeOverlayAppearance
        }
    }

    @Test func compatibility() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.original.write(to: url)
        var project = try RecordingProject.load(from: url)
        #expect(project.annotations.isEmpty)
        try project.save(to: url)
        #expect(try Data(contentsOf: url) == Self.original)
        project.annotations = [
            .init(startTime: 0, endTime: 2, shape: .box(.centeredRedaction)),
            .init(startTime: 2, endTime: 4, shape: .arrow(start: .zero, end: CGPoint(x: 1, y: 1)), color: .orange)
        ]
        project.trimRegions = [.init(startTime: 6, endTime: 7)]
        project.zoomSegments = [.init(startTime: 0, endTime: 3)]
        project.effectSegments.append(.init(startTime: 4, endTime: 8, payload: .blur(.init())))
        project.captions = [.init(startTime: 1, endTime: 2, text: "Test")]
        try project.save(to: url)
        #expect(try RecordingProject.load(from: url) == project)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try Data(contentsOf: url)
        let legacy = try decoder.decode(LegacyProject.self, from: data)
        #expect(legacy.effectSegments == project.effectSegments)
        #expect(legacy.trimRegions == project.trimRegions)
        #expect(legacy.zoomSegments == project.zoomSegments)
        #expect(legacy.captions == project.captions)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var marks = try #require(json["annotations"] as? [[String: Any]])
        var unknown = marks[0]
        unknown["id"] = UUID().uuidString
        unknown["shape"] = ["future": [:]]
        marks.insert(unknown, at: 1)
        json["annotations"] = marks
        let changed = try JSONSerialization.data(withJSONObject: json)
        #expect(try decoder.decode(RecordingProject.self, from: changed) == project)
    }

    @Test func zoomAndCursor() {
        let size = CGSize(width: 320, height: 240)
        let compositor = FrameCompositor(sourceSize: size, backgroundStyle: .default, outputScale: 1)
        let rect = NormalizedRect(x: 0.4, y: 0.3, width: 0.2, height: 0.4)
        let box = VideoAnnotation(startTime: 0, endTime: 3, shape: .box(rect))
        let frame = CIImage(color: .white).cropped(to: rect.cgRect(in: size))
            .composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
        let zoom = FrameTransform(scale: 2, translateX: 0.5, translateY: 0.5)
        let image = compositor.compose(frame: frame, zoomTransform: zoom, cursorPosition: nil,
                                       cursorImage: nil, annotations: [box], time: 1)
        let context = CIContext()
        func row(_ image: CIImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 320 * 4)
            context.render(image, toBitmap: &bytes, rowBytes: 320 * 4, bounds: CGRect(x: 0, y: 120, width: 320, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return bytes
        }
        let pixels = row(image)
        for edge in [96, 224] {
            let red = (edge-10..<edge+10).filter { pixels[$0*4] > 160 && pixels[$0*4+1] < 125 }
            #expect(red.count >= 7)
            #expect(abs(red.reduce(0, +) / max(1, red.count) - edge) <= 1)
        }
        let cursor = CIImage(color: .green).cropped(to: CGRect(x: 0, y: 0, width: 12, height: 12))
        let covered = compositor.compose(frame: frame, zoomTransform: zoom, cursorPosition: CGPoint(x: 0.4, y: 0.5),
            cursorImage: cursor, cursorHotspot: CGPoint(x: 0.5, y: 0.5), annotations: [box], time: 1)
        #expect(row(covered)[96 * 4 + 1] > 240)
    }
}

extension VideoAnnotationTests {
    @Test func retainsOnlyActiveLayersAcrossFadesAndEdits() throws {
        let renderer = VideoAnnotationRenderer(size: CGSize(width: 3840, height: 2160))
        var marks = (0..<10).map { index in
            VideoAnnotation(startTime: 0, endTime: index < 5 ? 2 : 4,
                            shape: .box(.init(x: 0.1, y: 0.1, width: 0.7, height: 0.7)))
        }
        let first = try #require(renderer.overlay(marks, at: 1))
        #expect(renderer.cachedCount == 10)
        for frame in 0..<90 {
            #expect(renderer.overlay(marks, at: 0.2 + Double(frame) / 60) === first)
        }
        #expect(renderer.overlay(marks, at: 1.95) !== first)
        #expect(renderer.cachedCount == 10)
        let second = try #require(renderer.overlay(marks, at: 2))
        #expect(renderer.cachedCount == 5)
        marks[7].color = .blue
        #expect(renderer.overlay(marks, at: 2.2) !== second)
        #expect(renderer.overlay([], at: 2.2) == nil)
        #expect(renderer.cachedCount == 0)
        #expect(renderer.overlay(marks, at: 0.1) != nil)
        #expect(renderer.cachedCount == 10)
        #expect(renderer.overlay(marks, at: 4) == nil)
        #expect(renderer.cachedCount == 0)
    }

    @Test func strokeWidthsInRecordingPoints() throws {
        let area = CGSize(width: 1920, height: 1080)
        let context = CIContext()
        for scale: CGFloat in [1, 2] {
            let size = area.applying(.init(scaleX: scale, y: scale))
            var project = RecordingProject(sourceVideoURL: URL(fileURLWithPath: "/synthetic.mov"),
                                           videoDuration: 2, videoSize: size, recordingAreaSize: area)
            let compositor = FrameCompositor(sourceSize: size, backgroundStyle: .default, outputScale: 1,
                                             annotationPixelsPerPoint: project.annotationPixelsPerPoint)
            let frame = CIImage(color: .black).cropped(to: .init(origin: .zero, size: size))
            let shapes: [VideoAnnotation.Shape] = [
                .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)),
                .arrow(start: .init(x: 0.25, y: 0.25), end: .init(x: 0.25, y: 0.75))
            ]
            for shape in shapes {
                let mark = VideoAnnotation(startTime: 0, endTime: 2, shape: shape, color: .white, lineWidth: 4)
                let output = compositor.compose(frame: frame, zoomTransform: .identity, cursorPosition: nil,
                                                cursorImage: nil, annotations: [mark], time: 1)
                var row = [UInt8](repeating: 0, count: 32 * 4)
                let scan = CGRect(x: size.width / 4 - 16, y: size.height / 2, width: 32, height: 1)
                context.render(output, toBitmap: &row, rowBytes: 128, bounds: scan,
                               format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                let pixels = (0..<32).filter { row[$0 * 4] > 127 }.count
                #expect(CGFloat(pixels) == 4 * scale)
            }
            project.recordingAreaSize = .zero
            #expect(project.annotationPixelsPerPoint == 1)
        }
    }

    @Test func squareCornersAndRotatedArrow() throws {
        let renderer = VideoAnnotationRenderer(size: CGSize(width: 320, height: 240))
        let context = CIContext()
        func alpha(_ mark: VideoAnnotation, _ x: Int, _ y: Int) throws -> UInt8 {
            let image = try #require(renderer.overlay([mark], at: 1))
            var bytes = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &bytes, rowBytes: 4,
                           bounds: CGRect(x: x, y: y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return bytes[3]
        }
        var box = VideoAnnotation(startTime: 0, endTime: 2,
                                  shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)))
        #expect(try alpha(box, 78, 58) < 5)
        box.rounded = false
        #expect(try alpha(box, 78, 58) > 245)
        #expect(try alpha(box, 160, 120) == 0)
        let arrow = VideoAnnotation(startTime: 0, endTime: 2,
                                    shape: .arrow(start: .init(x: 0.75, y: 0.25), end: .init(x: 0.25, y: 0.75)))
        #expect(try alpha(arrow, 160, 120) > 245)
        #expect(try alpha(arrow, 120, 90) > 245)
        #expect(try alpha(arrow, 120, 150) == 0)
    }

    @Test func strokesStaySharpAtTwiceSourceSize() throws {
        let size = CGSize(width: 320, height: 240)
        let renderer = VideoAnnotationRenderer(size: size)
        let context = CIContext()
        func scan(_ shape: VideoAnnotation.Shape, x: Int, y: Int, vertical: Bool) throws -> [Int] {
            let mark = VideoAnnotation(startTime: 0, endTime: 2, shape: shape, color: .white)
            let image = try #require(renderer.overlay([mark], at: 1)).transformed(by: .init(scaleX: 2, y: 2))
            let line = CGRect(x: x, y: y, width: vertical ? 1 : 20, height: vertical ? 20 : 1)
            var bytes = [UInt8](repeating: 0, count: 80)
            context.render(image, toBitmap: &bytes, rowBytes: vertical ? 4 : 80, bounds: line,
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return (0..<20).map { Int(bytes[$0 * 4 + 3]) }
        }
        let box = VideoAnnotation.Shape.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let arrow = VideoAnnotation.Shape.arrow(start: .init(x: 0.25, y: 0.5), end: .init(x: 0.75, y: 0.5))
        for row in [try scan(box, x: 150, y: 240, vertical: false),
                    try scan(arrow, x: 320, y: 230, vertical: true)] {
            #expect(row[6..<14].allSatisfy { $0 >= 245 })
            #expect(row.prefix(5).allSatisfy { $0 < 10 })
            #expect(row.suffix(5).allSatisfy { $0 < 10 })
        }
    }
}
