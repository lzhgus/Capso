import CoreGraphics
import Foundation
import Observation
import SharedKit

@MainActor
@Observable
public final class SubtitleSession {
    public private(set) var source: SubtitleSource
    public private(set) var position: TimeInterval = 0
    public private(set) var currentFrame: CGImage
    public var stack: SubtitleStack
    public var band: SubtitleBand {
        didSet {
            if band != oldValue {
                invalidateFrameGate()
            }
        }
    }
    private enum Cue {
        case manual(CGImage)
        case automatic(SubtitleDetector)
    }

    private actor GateRunner {
        private var gate: SubtitleFrameGate

        init(forceRecheckInterval: Int) {
            self.gate = SubtitleFrameGate(forceRecheckInterval: forceRecheckInterval)
        }

        func seed(with crop: CGImage) {
            gate.seed(with: crop)
        }

        func evaluate(_ crop: CGImage) -> SubtitleFrameGate.Evaluation {
            gate.evaluate(crop)
        }

        func commit(_ evaluation: SubtitleFrameGate.Evaluation) {
            gate.commit(evaluation)
        }
    }

    @ObservationIgnored private var lastCue: (rows: Range<Int>, cue: Cue)?
    @ObservationIgnored private var sessionVersion: UInt64 = 0

    public init(source: SubtitleSource, firstFrame: CGImage? = nil) async throws {
        let first: CGImage
        if let firstFrame {
            first = firstFrame
        } else {
            first = try await source.frame(0)
        }
        self.source = source
        self.currentFrame = first
        self.stack = SubtitleStack(firstFrame: first)
        self.band = SubtitleBand(frameHeight: first.height)
    }

    public func seek(to time: TimeInterval) async throws {
        try await syncPlayback(at: time)
        lastCue = nil
        invalidateFrameGate()
    }

    /// Following the player keeps the previous cue. Scrubbing or stepping
    /// explicitly starts a new scan from the edited composition.
    public func syncPlayback(at time: TimeInterval) async throws {
        guard let duration = source.duration else { return }
        let target = min(max(0, time), duration)
        let image = try await source.frame(target)
        try Task.checkCancellation()
        currentFrame = image
        position = target
    }

    private func refreshLiveFrame() async throws {
        if source.duration == nil {
            let image = try await source.frame(0)
            try Task.checkCancellation()
            currentFrame = image
        }
    }

    public func replaceFirstFrame() async throws {
        guard stack.strips.isEmpty else { return }
        try await refreshLiveFrame()
        stack = SubtitleStack(firstFrame: currentFrame)
        lastCue = nil
        invalidateFrameGate()
    }

    /// Updates the live screen capture source and first frame when the user resizes
    /// the selection during staging (before any subtitle strips have been appended).
    /// Preserves the subtitle band's normalized vertical position proportionally.
    public func updateScreenSelection(source: SubtitleSource, firstFrame: CGImage) {
        guard stack.strips.isEmpty else { return }
        let ratio = band.normalizedRange
        self.source = source
        self.currentFrame = firstFrame
        self.stack = SubtitleStack(firstFrame: firstFrame)
        self.band = SubtitleBand(frameHeight: firstFrame.height, normalizedRange: ratio)
        self.lastCue = nil
        invalidateFrameGate()
    }

    /// Async variant that falls back to sampling `source.frame(0)` when a synchronous
    /// snapshot crop is unavailable.
    public func refreshScreenSelection(source: SubtitleSource, firstFrame: CGImage?) async throws {
        guard stack.strips.isEmpty else { return }
        let resolved: CGImage
        if let firstFrame {
            resolved = firstFrame
        } else {
            resolved = try await source.frame(0)
        }
        try Task.checkCancellation()
        updateScreenSelection(source: source, firstFrame: resolved)
    }

    public func append() async throws {
        try await refreshLiveFrame()
        try stack.append(frame: currentFrame, rows: band.rows)
        lastCue = stack.strips.last.map { (band.rows, .manual($0.image)) }
        invalidateFrameGate()
    }

    private func invalidateFrameGate() {
        sessionVersion &+= 1
    }

    /// Keep the last captured cue across edits. Only recognize a manual strip if
    /// the user switches to automatic mode, even if playback has advanced.
    public func scan(
        startingAt playbackTime: TimeInterval? = nil,
        frameGateForceRecheckInterval: Int = 10,
        recognize: (CGImage) async throws -> String
    ) async throws {
        let rows = band.rows
        let scanVersion = sessionVersion
        try Task.checkCancellation()

        // Each scan owns an independent two-phase frame gate so a cancelled or
        // failed pass can never poison a subsequent scan's baseline.
        let gateRunner = GateRunner(forceRecheckInterval: frameGateForceRecheckInterval)

        var detector: SubtitleDetector
        switch lastCue?.rows == rows ? lastCue?.cue : nil {
        case .automatic(let saved):
            detector = saved
        case .manual(let strip):
            let baselineText = try await recognize(strip)
            try Task.checkCancellation()
            guard sessionVersion == scanVersion, band.rows == rows else { return }
            detector = SubtitleDetector(previous: baselineText)
            await gateRunner.seed(with: strip)
        case nil:
            let previous = try stack.strips.last?.image ?? stack.crop(frame: stack.firstFrame, rows: rows)
            let baselineText = try await recognize(previous)
            try Task.checkCancellation()
            guard sessionVersion == scanVersion, band.rows == rows else { return }
            detector = SubtitleDetector(previous: baselineText)
            await gateRunner.seed(with: previous)
        }
        let start = source.duration.map { min(max(0, playbackTime ?? position), $0) } ?? 0
        func processFrame(_ image: CGImage, at time: TimeInterval) async throws -> Bool {
            try Task.checkCancellation()
            guard sessionVersion == scanVersion, band.rows == rows else { return false }
            let crop = try stack.crop(frame: image, rows: rows)
            let evaluation = await gateRunner.evaluate(crop)
            try Task.checkCancellation()
            guard sessionVersion == scanVersion, band.rows == rows else { return false }

            if !evaluation.shouldRecognize {
                currentFrame = image
                position = time
                return true
            }

            let text = try await recognize(crop)
            try Task.checkCancellation()
            guard sessionVersion == scanVersion, band.rows == rows else { return false }

            if detector.accepts(text) {
                try stack.validateCanAppend(cropHeight: crop.height)
                let colorSpace = stack.firstFrame.colorSpace
                let preparedStrip = try await Task.detached(priority: .userInitiated) {
                    try SubtitleStack.makeCompactStrip(from: crop, colorSpace: colorSpace)
                }.value
                try Task.checkCancellation()
                guard sessionVersion == scanVersion, band.rows == rows else { return false }
                try stack.appendPreparedStrip(preparedStrip)
            }

            lastCue = (rows, .automatic(detector))
            currentFrame = image
            position = time
            await gateRunner.commit(evaluation)
            return true
        }

        if let duration = source.duration, let scanVideo = source.scanVideo {
            try await scanVideo(start, duration) { time, image in
                try await processFrame(image, at: time)
            }
            return
        }

        var sample = 0
        var time = start
        while true {
            try Task.checkCancellation()
            guard sessionVersion == scanVersion, band.rows == rows else { return }
            let image = try await source.frame(time)
            guard sessionVersion == scanVersion, band.rows == rows else { return }
            guard try await processFrame(image, at: time) else { return }
            if let duration = source.duration {
                if time >= duration { return }
                sample += 1
                time = min(duration, start + Double(sample) / 3)
            } else {
                try await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    @discardableResult
    public func render(savingPNGTo url: URL? = nil) async throws -> CGImage {
        try await Self.export(stack, to: url)
    }

    nonisolated private static func export(_ stack: SubtitleStack, to url: URL?) async throws -> CGImage {
        let image = try stack.render()
        guard let url else { return image }
        guard let data = ImageEncoders.default.encode(image, format: .png, quality: 1) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)
        return image
    }
}
