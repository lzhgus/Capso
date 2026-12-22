import EffectsKit
import Foundation
import Testing
@testable import EditorKit

@Suite("CapsoProjectBundle")
final class CapsoProjectBundleTests {
    private let root: URL
    private let video: URL
    private let cursor: URL
    private let bundle: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        video = root.appendingPathComponent("recording.mov")
        cursor = root.appendingPathComponent("telemetry.json")
        bundle = root.appendingPathComponent("Demo.capso", isDirectory: true)
        try Data("video".utf8).write(to: video)
        try Data("cursor".utf8).write(to: cursor)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeManifest(source: URL? = nil) -> CapsoProjectManifest {
        var project = RecordingProject(
            sourceVideoURL: source ?? video,
            cursorTelemetryURL: cursor,
            showsCursor: false,
            videoDuration: 42.5,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 960, height: 540),
            trimRegions: [
                TrimRegion(startTime: 0, endTime: 1.5),
                TrimRegion(startTime: 10, endTime: 12),
            ],
            zoomSegments: [ZoomSegment(startTime: 3, endTime: 6, zoomLevel: 2.25, source: .auto)],
            backgroundStyle: BackgroundStyle(
                enabled: true, colorType: .gradient, gradientAngle: 45, padding: 33, cornerRadius: 7
            ),
            cursorSmoothing: .floaty,
            hidesIdleCursor: false,
            audioTracks: [
                AudioTrackMix(id: 0, label: "System Audio", volume: 0.4),
                AudioTrackMix(id: 1, label: "Microphone", isMuted: true),
            ],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        project.effectSegments.append(RecordingEffectSegment(
            startTime: 7, endTime: 9,
            payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), radius: 24))
        ))
        return CapsoProjectManifest(
            outputFormat: "gif",
            exportQualityRawValue: "social",
            videoCodecRawValue: "hevc",
            project: project
        )
    }

    private func contents(of url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    private func writeManifestJSON(_ json: String) throws {
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: bundle.appendingPathComponent(CapsoProjectBundle.manifestFileName))
    }

    // MARK: - Manifest

    @Test("A manifest keeps every edit and export choice")
    func manifestRoundTrip() throws {
        let original = makeManifest()
        let url = root.appendingPathComponent("entry/project.json")
        try CapsoProjectBundle.saveManifest(original, to: url)

        let loaded = try CapsoProjectBundle.loadManifest(
            from: url, rebindingVideoURL: video, cursorTelemetryURL: cursor
        )
        #expect(loaded == original)
    }

    @Test("A manifest opens with the media found next to it, not the paths it was saved with")
    func manifestRebindsMedia() throws {
        let url = root.appendingPathComponent("project.json")
        try CapsoProjectBundle.saveManifest(makeManifest(), to: url)

        let moved = URL(fileURLWithPath: "/elsewhere/recording.mov")
        let loaded = try CapsoProjectBundle.loadManifest(
            from: url, rebindingVideoURL: moved, cursorTelemetryURL: nil
        )
        #expect(loaded.project.sourceVideoURL == moved)
        #expect(loaded.project.cursorTelemetryURL == nil)
    }

    @Test("A bare RecordingProject file still opens")
    func readsBareProject() throws {
        let url = root.appendingPathComponent("project.json")
        let project = makeManifest().project
        try project.save(to: url)

        let loaded = try CapsoProjectBundle.loadManifest(
            from: url, rebindingVideoURL: video, cursorTelemetryURL: cursor
        )
        #expect(loaded.project == project)
        #expect(loaded.schemaVersion == 1)
        #expect(loaded.exportQualityRawValue == nil)
    }

    // MARK: - Bundle

    @Test("A bundle is self-contained and opens after being moved")
    func bundleRoundTripAfterMove() throws {
        let original = makeManifest()
        try CapsoProjectBundle.saveBundle(original, to: bundle)
        #expect(try contents(of: bundle) == ["cursor.json", "media.mov", "project.json"])

        try FileManager.default.removeItem(at: video)
        try FileManager.default.removeItem(at: cursor)
        let moved = root.appendingPathComponent("Renamed.capso", isDirectory: true)
        try FileManager.default.moveItem(at: bundle, to: moved)

        let loaded = try CapsoProjectBundle.loadBundle(at: moved)
        #expect(loaded.project.sourceVideoURL.path == moved.appendingPathComponent("media.mov").path)
        #expect(loaded.project.cursorTelemetryURL?.path == moved.appendingPathComponent("cursor.json").path)
        #expect(try Data(contentsOf: loaded.project.sourceVideoURL) == Data("video".utf8))

        var expected = original
        expected.mediaFileName = "media.mov"
        expected.cursorTelemetryFileName = "cursor.json"
        expected.project.sourceVideoURL = loaded.project.sourceVideoURL
        expected.project.cursorTelemetryURL = loaded.project.cursorTelemetryURL
        expected.project.ownsSourceFile = false
        #expect(loaded == expected)
    }

    @Test("A bundle doesn't reveal where its media came from")
    func bundleOmitsLocalPaths() throws {
        try CapsoProjectBundle.saveBundle(makeManifest(), to: bundle)
        let json = try String(contentsOf: bundle.appendingPathComponent("project.json"), encoding: .utf8)
        #expect(!json.contains("file:"))
        #expect(!json.contains(root.lastPathComponent))
    }

    @Test("Media without an extension is stored as a movie, and missing cursor data is skipped")
    func bundleWithBareMedia() throws {
        let bare = root.appendingPathComponent("recording")
        try Data("video".utf8).write(to: bare)
        try FileManager.default.removeItem(at: cursor)

        try CapsoProjectBundle.saveBundle(makeManifest(source: bare), to: bundle)
        #expect(try contents(of: bundle) == ["media.mov", "project.json"])
        #expect(try CapsoProjectBundle.loadBundle(at: bundle).project.cursorTelemetryURL == nil)
    }

    @Test("Saving an open bundle only rewrites its manifest")
    func savesInPlace() throws {
        try CapsoProjectBundle.saveBundle(makeManifest(), to: bundle)
        let media = bundle.appendingPathComponent("media.mov")
        func inode() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: media.path)[.systemFileNumber] as? Int
        }
        let before = try inode()

        var manifest = try CapsoProjectBundle.loadBundle(at: bundle)
        manifest.project.trimRegions = []
        try CapsoProjectBundle.saveBundle(manifest, to: bundle)

        #expect(try inode() == before)
        #expect(try CapsoProjectBundle.loadBundle(at: bundle) == manifest)
        #expect(try contents(of: bundle) == ["cursor.json", "media.mov", "project.json"])
        #expect(try contents(of: root) == ["Demo.capso", "recording.mov", "telemetry.json"])
    }

    @Test("Saving over another bundle replaces all of it")
    func replacesExistingBundle() throws {
        try CapsoProjectBundle.saveBundle(makeManifest(), to: bundle)
        let other = root.appendingPathComponent("other.mp4")
        try Data("other".utf8).write(to: other)

        try CapsoProjectBundle.saveBundle(makeManifest(source: other), to: bundle)

        #expect(try contents(of: bundle) == ["cursor.json", "media.mp4", "project.json"])
        #expect(try contents(of: root) == ["Demo.capso", "other.mp4", "recording.mov", "telemetry.json"])
    }

    @Test("A failed save leaves the existing bundle untouched")
    func failedSaveKeepsExistingBundle() throws {
        try CapsoProjectBundle.saveBundle(makeManifest(), to: bundle)
        let saved = try CapsoProjectBundle.loadBundle(at: bundle)

        let missing = root.appendingPathComponent("gone.mov")
        #expect(throws: CapsoProjectError.missingMedia("gone.mov")) {
            try CapsoProjectBundle.saveBundle(makeManifest(source: missing), to: bundle)
        }

        // Fails after the media was already copied: the manifest can't be encoded.
        var unencodable = makeManifest()
        unencodable.project.videoDuration = .nan
        #expect(throws: (any Error).self) {
            try CapsoProjectBundle.saveBundle(unencodable, to: bundle)
        }

        #expect(try CapsoProjectBundle.loadBundle(at: bundle) == saved)
        #expect(try contents(of: root) == ["Demo.capso", "recording.mov", "telemetry.json"])
    }

    // MARK: - Camera

    private func makeCameraManifest() throws -> CapsoProjectManifest {
        let camera = root.appendingPathComponent("face.mov")
        try Data("camera".utf8).write(to: camera)
        var manifest = makeManifest()
        manifest.project.cameraVideoURL = camera
        manifest.project.cameraOverlay = CameraOverlayStyle(position: .topLeft, shape: .circle, sizeFraction: 0.3)
        return manifest
    }

    @Test("The camera video travels with a bundle, without its original path")
    func cameraRoundTripAfterMove() throws {
        let original = try makeCameraManifest()
        try CapsoProjectBundle.saveBundle(original, to: bundle)
        #expect(try contents(of: bundle) == ["camera.mov", "cursor.json", "media.mov", "project.json"])
        let json = try String(contentsOf: bundle.appendingPathComponent("project.json"), encoding: .utf8)
        #expect(!json.contains("file:") && !json.contains("face.mov") && !json.contains(root.lastPathComponent))

        try FileManager.default.removeItem(at: try #require(original.project.cameraVideoURL))
        let moved = root.appendingPathComponent("Renamed.capso", isDirectory: true)
        try FileManager.default.moveItem(at: bundle, to: moved)

        let loaded = try CapsoProjectBundle.loadBundle(at: moved)
        #expect(loaded.schemaVersion == 1)
        #expect(loaded.cameraFileName == "camera.mov")
        #expect(loaded.project.cameraOverlay == original.project.cameraOverlay)
        let camera = try #require(loaded.project.cameraVideoURL)
        #expect(camera.path == moved.appendingPathComponent("camera.mov").path)
        #expect(try Data(contentsOf: camera) == Data("camera".utf8))
    }

    @Test("Saving in place keeps the camera video, or takes in a new one")
    func cameraSavesInPlace() throws {
        try CapsoProjectBundle.saveBundle(try makeCameraManifest(), to: bundle)
        var manifest = try CapsoProjectBundle.loadBundle(at: bundle)
        manifest.project.cameraOverlay.enabled = false
        try CapsoProjectBundle.saveBundle(manifest, to: bundle)
        #expect(try CapsoProjectBundle.loadBundle(at: bundle) == manifest)

        let other = root.appendingPathComponent("other.mov")
        try Data("other".utf8).write(to: other)
        manifest.project.cameraVideoURL = other
        try CapsoProjectBundle.saveBundle(manifest, to: bundle)
        let camera = try #require(try CapsoProjectBundle.loadBundle(at: bundle).project.cameraVideoURL)
        #expect(try Data(contentsOf: camera) == Data("other".utf8))
        #expect(try contents(of: bundle) == ["camera.mov", "cursor.json", "media.mov", "project.json"])
    }

    @Test("A missing camera video doesn't stop a project from being saved or opened")
    func missingCamera() throws {
        let manifest = try makeCameraManifest()
        try CapsoProjectBundle.saveBundle(manifest, to: bundle)
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("camera.mov"))
        #expect(try CapsoProjectBundle.loadBundle(at: bundle).project.cameraVideoURL == nil)

        try FileManager.default.removeItem(at: try #require(manifest.project.cameraVideoURL))
        try CapsoProjectBundle.saveBundle(manifest, to: bundle)
        #expect(try CapsoProjectBundle.loadBundle(at: bundle).cameraFileName == nil)
    }

    @Test("Camera names outside the bundle are ignored", arguments: ["../face.mov", "..", "/tmp/face.mov", ""])
    func cameraOutsideBundle(name: String) throws {
        var manifest = try makeCameraManifest()
        try CapsoProjectBundle.saveBundle(manifest, to: bundle)
        manifest.mediaFileName = "media.mov"
        manifest.cameraFileName = name
        try CapsoProjectBundle.saveManifest(manifest, to: bundle.appendingPathComponent("project.json"))
        #expect(try CapsoProjectBundle.loadBundle(at: bundle).project.cameraVideoURL == nil)
    }

    @Test("A manifest opens with the camera video found next to it")
    func manifestRebindsCamera() throws {
        let url = root.appendingPathComponent("project.json")
        try CapsoProjectBundle.saveManifest(try makeCameraManifest(), to: url)
        let moved = URL(fileURLWithPath: "/elsewhere/camera.mov")
        func load(_ camera: URL?) throws -> URL? {
            try CapsoProjectBundle.loadManifest(
                from: url, rebindingVideoURL: video, cursorTelemetryURL: nil, cameraVideoURL: camera
            ).project.cameraVideoURL
        }
        #expect(try load(moved) == moved)
        #expect(try load(nil) == nil)
    }

    // MARK: - Damaged bundles

    @Test("Missing files are reported")
    func missingFiles() throws {
        #expect(throws: CapsoProjectError.missingManifest) {
            try CapsoProjectBundle.loadBundle(at: bundle)
        }
        try CapsoProjectBundle.saveBundle(makeManifest(), to: bundle)
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("media.mov"))
        #expect(throws: CapsoProjectError.missingMedia("media.mov")) {
            try CapsoProjectBundle.loadBundle(at: bundle)
        }
    }

    @Test("A newer schema is refused even when the rest can't be read")
    func newerSchema() throws {
        try writeManifestJSON(#"{"schemaVersion": 999, "project": "unknown"}"#)
        #expect(throws: CapsoProjectError.unsupportedSchemaVersion(999)) {
            try CapsoProjectBundle.loadBundle(at: bundle)
        }
    }

    @Test("Unreadable manifests and names outside the bundle are refused")
    func invalidManifests() throws {
        try writeManifestJSON("not json")
        #expect(throws: CapsoProjectError.invalidBundle) {
            try CapsoProjectBundle.loadBundle(at: bundle)
        }

        var escaping = makeManifest()
        escaping.mediaFileName = "../recording.mov"
        try CapsoProjectBundle.saveManifest(escaping, to: bundle.appendingPathComponent("project.json"))
        #expect(throws: CapsoProjectError.invalidBundle) {
            try CapsoProjectBundle.loadBundle(at: bundle)
        }
    }

    @Test("Custom sticker images are copied into project bundles and rebound when moved")
    func customStickerImagesMoveWithBundle() throws {
        let externalSticker = root.appendingPathComponent("logo.png")
        let stickerBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try stickerBytes.write(to: externalSticker)

        var manifest = makeManifest()
        let segmentID = UUID()
        manifest.project.effectSegments = [
            RecordingEffectSegment(
                id: segmentID,
                startTime: 0,
                endTime: 3,
                payload: .sticker(StickerEffectPayload(assetIdentifier: "", customImagePath: externalSticker.path))
            ),
        ]

        try CapsoProjectBundle.saveBundle(manifest, to: bundle)

        // Manifest on disk must not store this Mac's external path.
        let rawJSON = try String(contentsOf: bundle.appendingPathComponent(CapsoProjectBundle.manifestFileName), encoding: .utf8)
        #expect(!rawJSON.contains(externalSticker.path))
        #expect(rawJSON.contains("sticker-\(segmentID.uuidString).png"))

        // Delete external source AND move bundle to a new folder.
        try FileManager.default.removeItem(at: externalSticker)
        let moved = root.appendingPathComponent("Moved.capso")
        try FileManager.default.moveItem(at: bundle, to: moved)

        let loaded = try CapsoProjectBundle.loadBundle(at: moved)
        guard case .sticker(let payload) = loaded.project.effectSegments.first?.payload else {
            Issue.record("Expected sticker effect segment")
            return
        }
        let reboundPath = try #require(payload.customImagePath)
        #expect(reboundPath == moved.appendingPathComponent("sticker-\(segmentID.uuidString).png").path)
        #expect(try Data(contentsOf: URL(fileURLWithPath: reboundPath)) == stickerBytes)

        // In-place re-save keeps the bundled sticker intact.
        try CapsoProjectBundle.saveBundle(loaded, to: moved)
        let reloaded = try CapsoProjectBundle.loadBundle(at: moved)
        guard case .sticker(let reloadedPayload) = reloaded.project.effectSegments.first?.payload else {
            Issue.record("Expected sticker effect segment after re-save")
            return
        }
        #expect(reloadedPayload.customImagePath == reboundPath)
    }
}
