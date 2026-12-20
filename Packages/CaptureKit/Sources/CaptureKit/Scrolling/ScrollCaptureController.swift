// Packages/CaptureKit/Sources/CaptureKit/Scrolling/ScrollCaptureController.swift
import CoreGraphics
import Foundation
import Synchronization
import Vision
@preconcurrency import ScreenCaptureKit

public struct ScrollCaptureConfig: Sendable {
    public let captureRect: CGRect
    public let displayID: CGDirectDisplayID
    public let mode: ScrollMode
    public let maxHeight: Int
    public let maxPixels: Int
    public let maxBitmapBytes: Int

    public init(
        captureRect: CGRect,
        displayID: CGDirectDisplayID,
        mode: ScrollMode = .manual,
        maxHeight: Int = ScrollStitcher.defaultMaxHeight,
        maxPixels: Int = ScrollStitcher.defaultMaxPixels,
        maxBitmapBytes: Int = ScrollStitcher.defaultMaxBitmapBytes
    ) {
        self.captureRect = captureRect
        self.displayID = displayID
        self.mode = mode
        self.maxHeight = maxHeight
        self.maxPixels = maxPixels
        self.maxBitmapBytes = maxBitmapBytes
    }
}

public enum ScrollMode: Sendable {
    case auto
    case manual
}

public struct ScrollCaptureProgress: Sendable {
    public let currentHeight: Int
    public let maxHeight: Int
    public let frameCount: Int
    public let previewImage: CGImage?

    public init(
        currentHeight: Int,
        maxHeight: Int,
        frameCount: Int,
        previewImage: CGImage? = nil
    ) {
        self.currentHeight = currentHeight
        self.maxHeight = maxHeight
        self.frameCount = frameCount
        self.previewImage = previewImage
    }
}

public final class ScrollCaptureController: @unchecked Sendable {
    private let config: ScrollCaptureConfig
    private let stitcher: ScrollStitcher
    private enum StopRequest { case finish, discard }
    private let stopRequest = Mutex<StopRequest?>(nil)
    private let frameProvider: (@Sendable () async -> CGImage?)?
    private var frameCount = 0

    /// A/B frame model. `shotA` is the last frame that was stitched.
    private var shotA: CGImage?
    private var shotAData: CFData?
    private var shotACropped: CGImage?
    private var fixedRegions: FixedRegions?

    /// Cached ScreenCaptureKit objects (created once, reused)
    private var cachedCapture: (filter: SCContentFilter, configuration: SCStreamConfiguration)?

    public var currentMergedImage: CGImage? { stitcher.mergedImage }
    public var currentPreviewImage: CGImage? { stitcher.previewImage }
    internal var lockedFixedRegionsForTesting: FixedRegions? { fixedRegions }

    public init(config: ScrollCaptureConfig, frameProvider: (@Sendable () async -> CGImage?)? = nil) {
        self.config = config
        self.stitcher = ScrollStitcher(
            maxHeight: config.maxHeight,
            maxPixels: config.maxPixels,
            maxBitmapBytes: config.maxBitmapBytes
        )
        self.frameProvider = frameProvider
    }

    @discardableResult
    public func start(
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void,
        onComplete: @escaping @Sendable (CGImage?) -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [self] in
            let result = await self.runCaptureLoop(onProgress: onProgress)
            guard !isDiscarded else { return }
            onComplete(result)
        }
    }

    /// Finish with the stitched image. Discard always wins if both actions arrive.
    public func stop() {
        stopRequest.withLock { if $0 == nil { $0 = .finish } }
    }

    public func cancel() {
        stopRequest.withLock { $0 = .discard }
    }

    private var isStopped: Bool { Task.isCancelled || stopRequest.withLock { $0 != nil } }
    private var isDiscarded: Bool { Task.isCancelled || stopRequest.withLock { $0 == .discard } }

    // MARK: - Capture Loop

    private func runCaptureLoop(
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void
    ) async -> CGImage? {
        // Capture initial frame
        guard !isDiscarded, let firstFrame = await captureFrame(), !isDiscarded else { return nil }
        stitcher.setInitialFrame(firstFrame)
        guard stitcher.totalHeight > 0 else { return nil }
        shotA = firstFrame
        shotAData = firstFrame.dataProvider?.data
        shotACropped = nil
        frameCount = 1

        let effectiveMaxHeight = stitcher.effectiveMaxHeight
        onProgress(ScrollCaptureProgress(
            currentHeight: stitcher.totalHeight,
            maxHeight: effectiveMaxHeight,
            frameCount: frameCount,
            previewImage: stitcher.previewImage
        ))

        // A pause in scrolling keeps the capture open.
        captureLoop: while !isStopped {
            if stitcher.totalHeight >= effectiveMaxHeight { break }

            try? await Task.sleep(for: .milliseconds(150))
            guard !isStopped else { break }

            guard let shotB = await captureFrame() else { continue }
            guard !isStopped else { break }

            // Skip if identical (user not scrolling); reuse cached shotA bytes.
            let dataB = shotB.dataProvider?.data
            if let dataA = shotAData,
               let dataB,
               CFDataGetLength(dataA) == CFDataGetLength(dataB),
               memcmp(CFDataGetBytePtr(dataA)!, CFDataGetBytePtr(dataB)!, CFDataGetLength(dataA)) == 0 {
                continue
            }

            // Defer locking sticky header/footer until a real downward scroll
            // (offset >= 3) is confirmed so pre-scroll cursor blinks or clock
            // ticks cannot permanently freeze bogus fixed regions.
            let candidateRegions = fixedRegions ?? FixedRegions.detect(
                frame1: shotA!,
                data1: shotAData,
                frame2: shotB,
                data2: dataB
            )

            guard let area = candidateRegions.scrollingArea(in: shotA!) else { continue }
            let croppedA: CGImage
            if fixedRegions != nil, let cached = shotACropped {
                croppedA = cached
            } else {
                guard let fresh = shotA!.cropping(to: area) else { continue }
                if fixedRegions != nil {
                    shotACropped = fresh
                }
                croppedA = fresh
            }
            guard let croppedB = shotB.cropping(to: area),
                  let offset = Self.verticalOffset(croppedEarlier: croppedA, croppedLater: croppedB),
                  offset >= 3 else { continue }

            if fixedRegions == nil {
                let effectiveFooter = (candidateRegions.footer > 0 && candidateRegions.footer < shotB.height)
                    ? candidateRegions.footer
                    : 0
                guard offset < shotB.height - effectiveFooter else { continue }
                fixedRegions = candidateRegions
                stitcher.setFooterHeight(candidateRegions.footer)
                shotACropped = croppedA
            }

            switch stitcher.stitch(newFrame: shotB, detectedOffset: offset) {
            case .stitched:
                shotA = shotB
                shotAData = dataB
                shotACropped = croppedB
                frameCount += 1
                onProgress(ScrollCaptureProgress(
                    currentHeight: stitcher.totalHeight,
                    maxHeight: effectiveMaxHeight,
                    frameCount: frameCount,
                    previewImage: stitcher.previewImage
                ))
            case .limitReached:
                break captureLoop
            case .noChange, .reversedScroll, .alignmentFailed:
                break
            }
        }

        return isDiscarded ? nil : stitcher.finish()
    }

    // MARK: - Frame Capture

    private func captureFrame() async -> CGImage? {
        if let frameProvider { return await frameProvider() }
        do {
            let filter: SCContentFilter
            let streamConfig: SCStreamConfiguration
            if let cachedCapture {
                (filter, streamConfig) = cachedCapture
            } else {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: false
                )
                guard let display = content.displays.first(where: {
                    $0.displayID == config.displayID
                }) else {
                    return nil
                }

                let excludedBundleIDs: Set<String> = [
                    "com.apple.dock",
                    "com.apple.controlcenter",
                    "com.apple.notificationcenterui",
                    "com.apple.Spotlight",
                ]
                // The user can show a preview window after the first capture.
                let pid = ProcessInfo.processInfo.processIdentifier
                let excludedApps = content.applications.filter {
                    $0.processID == pid || excludedBundleIDs.contains($0.bundleIdentifier)
                }
                filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
                streamConfig = SCStreamConfiguration()
                streamConfig.captureResolution = .best
                streamConfig.showsCursor = false
                streamConfig.sourceRect = config.captureRect
                let scale = CGFloat(filter.pointPixelScale)
                streamConfig.width = Int(config.captureRect.width * scale)
                streamConfig.height = Int(config.captureRect.height * scale)

                if excludedApps.contains(where: { $0.processID == pid }) {
                    cachedCapture = (filter, streamConfig)
                }
            }

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: streamConfig)
        } catch {
            return nil
        }
    }

    // MARK: - Vision Offset Detection

    /// Rows that stay put while the page scrolls.
    struct FixedRegions: Equatable {
        var header = 0
        var footer = 0

        static func detect(
            frame1: CGImage,
            data1: CFData? = nil,
            frame2: CGImage,
            data2: CFData? = nil
        ) -> FixedRegions {
            let detected = HeaderDetector.detectFixedRegions(
                frame1: frame1,
                data1: data1,
                frame2: frame2,
                data2: data2
            )
            return FixedRegions(header: detected.header, footer: detected.footer)
        }

        func scrollingArea(in frame: CGImage) -> CGRect? {
            let rect = CGRect(
                x: 0, y: header,
                width: frame.width, height: frame.height - header - footer
            )
            return rect.height > 0 ? rect : nil
        }
    }

    /// How many pixel rows `later` is scrolled down relative to `earlier`
    /// (negative when scrolled up), measured only inside the scrolling area.
    static func verticalOffset(from earlier: CGImage, to later: CGImage, ignoring fixed: FixedRegions) -> Int? {
        guard let area = fixed.scrollingArea(in: earlier),
              let a = earlier.cropping(to: area),
              let b = later.cropping(to: area) else { return nil }
        return verticalOffset(croppedEarlier: a, croppedLater: b)
    }

    private static func verticalOffset(croppedEarlier a: CGImage, croppedLater b: CGImage) -> Int? {
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: a)
        do {
            try VNImageRequestHandler(cgImage: b, options: [:]).perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
            return nil
        }
        return Int(observation.alignmentTransform.ty.rounded())
    }
}
