import AVFoundation
import EditorKit
import ExportKit

/// Runs in a private fixture directory, once as the exporter and once as its worker.
/// Only this test executable observes AVAssetWriterInput. Neither the app nor the
/// XCTest host has its methods changed.
@main
enum CompositionProbe {
    static func main() async throws {
        guard let original = class_getInstanceMethod(AVAssetWriterInput.self, #selector(AVAssetWriterInput.append(_:))),
              let observer = class_getInstanceMethod(AVAssetWriterInput.self, #selector(AVAssetWriterInput.observeFrame(_:)))
        else { throw ExportError.frameExtractionFailed }
        method_exchangeImplementations(original, observer)
        CompositionWorker.runIfRequested()

        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let data = try Data(contentsOf: directory.appendingPathComponent("project.json"))
        let project = try JSONDecoder().decode(RecordingProject.self, from: data)
        for worker in [true, false] {
            let launch = CompositionWorker.Launch { process, _ in
                guard worker else { throw POSIXError(.ENOENT) }
                process.currentDirectoryURL = directory
                try process.run()
            }
            _ = try await RecordingProjectExporter(project: project, workerLaunch: launch).export(
                format: .mp4, quality: .maximum, codec: .h264,
                destination: directory.appendingPathComponent(worker ? "probe-worker.mp4" : "probe-local.mp4"),
                progress: { _ in }, status: { _ in }
            )
        }
    }
}

private extension AVAssetWriterInput {
    @objc dynamic func observeFrame(_ sample: CMSampleBuffer) -> Bool {
        if mediaType == .video {
            guard let image = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(image) else { return false }
            let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
            var pixels = Data(capacity: width * height * 4)
            for row in 0..<height {
                let start = base.advanced(by: row * CVPixelBufferGetBytesPerRow(image))
                pixels.append(start.assumingMemoryBound(to: UInt8.self), count: width * 4)
            }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).convertScale(60000, method: .default)
            let route = CommandLine.arguments.count == 1 ? "local" : "worker"
            let file = URL(fileURLWithPath: "\(route)-\(time.value).bgra")
            do { try pixels.write(to: file, options: .withoutOverwriting) }
            catch { return false }
        }
        // After exchanging implementations this calls the original append.
        return observeFrame(sample)
    }
}
