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
