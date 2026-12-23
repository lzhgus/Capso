// Packages/EditorKit/Sources/EditorKit/ProjectUndoStack.swift

import CoreGraphics
import Foundation

// MARK: - ProjectSection

/// Logical domain sections of `RecordingProject`, used for inspecting deltas and routing
/// granular state updates.
public struct ProjectSection: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let canvas     = ProjectSection(rawValue: 1 << 0)
    public static let timeline   = ProjectSection(rawValue: 1 << 1)
    public static let audio      = ProjectSection(rawValue: 1 << 2)
    public static let captions   = ProjectSection(rawValue: 1 << 3)
    public static let cursor     = ProjectSection(rawValue: 1 << 4)
    public static let camera     = ProjectSection(rawValue: 1 << 5)
    public static let keystrokes = ProjectSection(rawValue: 1 << 6)
    public static let metadata   = ProjectSection(rawValue: 1 << 7)
}

// MARK: - ArraySlicePatch

/// Minimal contiguous subrange patch between two `Array` snapshots.
///
/// Uses an O(1) CoW buffer-identity check to short-circuit unchanged arrays, and stores only the
/// differing contiguous subrange when an array mutates (e.g. editing 1 cue in a 2,000-cue subtitle
/// track retains only `[oldCue]` and `[newCue]`).
public struct ArraySlicePatch<Element: Equatable & Sendable>: Equatable, Sendable {
    /// Start index in both `old` and `new` where the differing contiguous slice begins.
    public let startIndex: Int
    /// Elements removed from `old` starting at `startIndex`.
    public let oldElements: [Element]
    /// Elements inserted into `new` starting at `startIndex`.
    public let newElements: [Element]

    public init(startIndex: Int, oldElements: [Element], newElements: [Element]) {
        self.startIndex = startIndex
        self.oldElements = oldElements
        self.newElements = newElements
    }

    /// Computes a minimal contiguous patch from `old` to `new`, returning `nil` when equal.
    public static func diff(from old: [Element], to new: [Element]) -> ArraySlicePatch<Element>? {
        let oldCount = old.count
        let newCount = new.count
        if oldCount == 0 && newCount == 0 {
            return nil
        }

        return old.withUnsafeBufferPointer { oBuf in
            new.withUnsafeBufferPointer { nBuf in
                if oldCount == newCount && oBuf.baseAddress == nBuf.baseAddress {
                    return nil
                }
                let minCount = min(oldCount, newCount)
                var prefix = 0
                while prefix < minCount && oBuf[prefix] == nBuf[prefix] {
                    prefix &+= 1
                }
                if prefix == oldCount && prefix == newCount {
                    return nil
                }

                var oldEnd = oldCount
                var newEnd = newCount
                while oldEnd > prefix && newEnd > prefix && oBuf[oldEnd &- 1] == nBuf[newEnd &- 1] {
                    oldEnd &-= 1
                    newEnd &-= 1
                }

                return ArraySlicePatch(
                    startIndex: prefix,
                    oldElements: Array(oBuf[prefix..<oldEnd]),
                    newElements: Array(nBuf[prefix..<newEnd])
                )
            }
        }
    }

    public func applyingForward(to array: inout [Element]) {
        if oldElements.count == 1 && newElements.count == 1 && startIndex >= 0 && startIndex < array.count {
            array[startIndex] = newElements[0]
            return
        }
        let clampedStart = min(max(0, startIndex), array.count)
        let endIndex = min(array.count, clampedStart + oldElements.count)
        array.replaceSubrange(clampedStart..<endIndex, with: newElements)
    }

    public func applyingBackward(to array: inout [Element]) {
        if oldElements.count == 1 && newElements.count == 1 && startIndex >= 0 && startIndex < array.count {
            array[startIndex] = oldElements[0]
            return
        }
        let clampedStart = min(max(0, startIndex), array.count)
        let endIndex = min(array.count, clampedStart + newElements.count)
        array.replaceSubrange(clampedStart..<endIndex, with: oldElements)
    }

    public func inverted() -> ArraySlicePatch<Element> {
        ArraySlicePatch(startIndex: startIndex, oldElements: newElements, newElements: oldElements)
    }

    public var estimatedRetainedBytes: Int {
        MemoryLayout<Self>.size
            + (oldElements.count + newElements.count) * MemoryLayout<Element>.stride
    }
}

// MARK: - Internal Boxing Helpers

/// Immutable reference box for large value payloads so `ProjectDelta.FieldChange` stays ≤ 24 bytes
/// and scalar field edits (e.g. `backgroundStyle.padding`) allocate zero heap memory.
internal final class DeltaBox<Value: Equatable & Sendable>: @unchecked Sendable, Equatable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }

    static func == (lhs: DeltaBox<Value>, rhs: DeltaBox<Value>) -> Bool {
        lhs === rhs || lhs.value == rhs.value
    }
}

internal final class DeltaPairBox<Value: Equatable & Sendable>: @unchecked Sendable, Equatable {
    let old: Value
    let new: Value

    init(old: Value, new: Value) {
        self.old = old
        self.new = new
    }

    var inverted: DeltaPairBox<Value> {
        DeltaPairBox(old: new, new: old)
    }

    static func == (lhs: DeltaPairBox<Value>, rhs: DeltaPairBox<Value>) -> Bool {
        lhs === rhs || (lhs.old == rhs.old && lhs.new == rhs.new)
    }
}

// MARK: - ProjectDelta

/// Compact, lossless, bidirectional structural diff between two `RecordingProject` values.
///
/// Covers all 33 stored properties of `RecordingProject` (with sub-field granularity on
/// `BackgroundStyle` and minimal subrange patches on all 8 array properties). Unchanged arrays
/// are skipped in O(1) via CoW storage-pointer checks, and single scalar edits (like dragging
/// `backgroundStyle.padding`) are stored inline in ~24 bytes with zero heap allocations.
public struct ProjectDelta: Sendable, Equatable {

    internal enum FieldChange: Sendable, Equatable {
        // Inline scalar pairs (<= 16 bytes, zero heap allocation)
        case showsCursor(old: Bool, new: Bool)
        case cursorScale(old: Double, new: Double)
        case videoDuration(old: TimeInterval, new: TimeInterval)
        case hidesIdleCursor(old: Bool, new: Bool)
        case motionBlur(old: MotionBlurLevel, new: MotionBlurLevel)
        case normalizeAudio(old: Bool, new: Bool)
        case ownsSourceFile(old: Bool, new: Bool)
        case createdAt(old: Date, new: Date)

        // Fine-grained BackgroundStyle scalar fields (inline, zero heap allocation)
        case backgroundEnabled(old: Bool, new: Bool)
        case backgroundColorType(old: BackgroundColorType, new: BackgroundColorType)
        case backgroundGradientAngle(old: Double, new: Double)
        case backgroundPadding(old: Double, new: Double)
        case backgroundCornerRadius(old: Double, new: Double)
        case backgroundShadowEnabled(old: Bool, new: Bool)
        case backgroundShadowRadius(old: Double, new: Double)
        case backgroundShadowOpacity(old: Double, new: Double)
        case backgroundAspectRatio(old: VideoAspectRatio, new: VideoAspectRatio)

        // Boxed larger value pairs (8-byte pointer keeps enum stride at 24 bytes)
        case id(DeltaPairBox<UUID>)
        case sourceVideoURL(DeltaPairBox<URL>)
        case cursorTelemetryURL(DeltaPairBox<URL?>)
        case cameraVideoURL(DeltaPairBox<URL?>)
        case videoSize(DeltaPairBox<CGSize>)
        case recordingAreaSize(DeltaPairBox<CGSize>)
        case backgroundSolidColor(DeltaPairBox<CodableColor>)
        case backgroundGradientFrom(DeltaPairBox<CodableColor>)
        case backgroundGradientTo(DeltaPairBox<CodableColor>)
        case cursorSmoothing(DeltaPairBox<CursorSmoothingConfig>)
        case cropRect(DeltaPairBox<NormalizedRect?>)
        case aspectRatio(DeltaPairBox<CanvasAspectRatio>)
        case deviceFrame(DeltaPairBox<DeviceFrameStyle>)
        case cursorStyle(DeltaPairBox<CursorStyleConfig>)
        case audioMix(DeltaPairBox<AudioMixSettings>)
        case subtitleStyle(DeltaPairBox<SubtitleStyle>)
        case cameraOverlay(DeltaPairBox<CameraOverlayStyle>)
        case keystrokeOverlay(DeltaPairBox<KeystrokeOverlayStyle>)
        case captionStyle(DeltaPairBox<CaptionStyle>)

        // Minimal contiguous subrange patches for all 8 array fields
        case trimRegions(DeltaBox<ArraySlicePatch<TrimRegion>>)
        case effectSegments(DeltaBox<ArraySlicePatch<RecordingEffectSegment>>)
        case markers(DeltaBox<ArraySlicePatch<RecordingMarker>>)
        case speedSegments(DeltaBox<ArraySlicePatch<SpeedSegment>>)
        case freezeFrameSegments(DeltaBox<ArraySlicePatch<FreezeFrameSegment>>)
        case subtitleCues(DeltaBox<ArraySlicePatch<SubtitleCue>>)
        case audioTracks(DeltaBox<ArraySlicePatch<AudioTrackMix>>)
        case captions(DeltaBox<ArraySlicePatch<CaptionCue>>)

        var section: ProjectSection {
            switch self {
            case .backgroundEnabled, .backgroundColorType, .backgroundGradientAngle,
                 .backgroundPadding, .backgroundCornerRadius, .backgroundShadowEnabled,
                 .backgroundShadowRadius, .backgroundShadowOpacity, .backgroundAspectRatio,
                 .backgroundSolidColor, .backgroundGradientFrom, .backgroundGradientTo,
                 .cropRect, .aspectRatio, .deviceFrame, .motionBlur, .videoSize, .recordingAreaSize:
                return .canvas
            case .trimRegions, .effectSegments, .markers, .speedSegments, .freezeFrameSegments,
                 .videoDuration:
                return .timeline
            case .audioMix, .audioTracks, .normalizeAudio:
                return .audio
            case .subtitleCues, .subtitleStyle, .captions, .captionStyle:
                return .captions
            case .showsCursor, .cursorScale, .cursorSmoothing, .hidesIdleCursor, .cursorStyle,
                 .cursorTelemetryURL:
                return .cursor
            case .cameraVideoURL, .cameraOverlay:
                return .camera
            case .keystrokeOverlay:
                return .keystrokes
            case .id, .sourceVideoURL, .createdAt, .ownsSourceFile:
                return .metadata
            }
        }

        func applyForward(to project: inout RecordingProject) {
            switch self {
            case .showsCursor(_, let new): project.showsCursor = new
            case .cursorScale(_, let new): project.cursorScale = new
            case .videoDuration(_, let new): project.videoDuration = new
            case .hidesIdleCursor(_, let new): project.hidesIdleCursor = new
            case .motionBlur(_, let new): project.motionBlur = new
            case .normalizeAudio(_, let new): project.normalizeAudio = new
            case .ownsSourceFile(_, let new): project.ownsSourceFile = new
            case .createdAt(_, let new): project.createdAt = new

            case .backgroundEnabled(_, let new): project.backgroundStyle.enabled = new
            case .backgroundColorType(_, let new): project.backgroundStyle.colorType = new
            case .backgroundGradientAngle(_, let new): project.backgroundStyle.gradientAngle = new
            case .backgroundPadding(_, let new): project.backgroundStyle.padding = new
            case .backgroundCornerRadius(_, let new): project.backgroundStyle.cornerRadius = new
            case .backgroundShadowEnabled(_, let new): project.backgroundStyle.shadowEnabled = new
            case .backgroundShadowRadius(_, let new): project.backgroundStyle.shadowRadius = new
            case .backgroundShadowOpacity(_, let new): project.backgroundStyle.shadowOpacity = new
            case .backgroundAspectRatio(_, let new): project.backgroundStyle.aspectRatio = new

            case .id(let box): project.id = box.new
            case .sourceVideoURL(let box): project.sourceVideoURL = box.new
            case .cursorTelemetryURL(let box): project.cursorTelemetryURL = box.new
            case .cameraVideoURL(let box): project.cameraVideoURL = box.new
            case .videoSize(let box): project.videoSize = box.new
            case .recordingAreaSize(let box): project.recordingAreaSize = box.new
            case .backgroundSolidColor(let box): project.backgroundStyle.solidColor = box.new
            case .backgroundGradientFrom(let box): project.backgroundStyle.gradientFrom = box.new
            case .backgroundGradientTo(let box): project.backgroundStyle.gradientTo = box.new
            case .cursorSmoothing(let box): project.cursorSmoothing = box.new
            case .cropRect(let box): project.cropRect = box.new
            case .aspectRatio(let box): project.aspectRatio = box.new
            case .deviceFrame(let box): project.deviceFrame = box.new
            case .cursorStyle(let box): project.cursorStyle = box.new
            case .audioMix(let box): project.audioMix = box.new
            case .subtitleStyle(let box): project.subtitleStyle = box.new
            case .cameraOverlay(let box): project.cameraOverlay = box.new
            case .keystrokeOverlay(let box): project.keystrokeOverlay = box.new
            case .captionStyle(let box): project.captionStyle = box.new

            case .trimRegions(let box): box.value.applyingForward(to: &project.trimRegions)
            case .effectSegments(let box): box.value.applyingForward(to: &project.effectSegments)
            case .markers(let box): box.value.applyingForward(to: &project.markers)
            case .speedSegments(let box): box.value.applyingForward(to: &project.speedSegments)
            case .freezeFrameSegments(let box): box.value.applyingForward(to: &project.freezeFrameSegments)
            case .subtitleCues(let box): box.value.applyingForward(to: &project.subtitleCues)
            case .audioTracks(let box): box.value.applyingForward(to: &project.audioTracks)
            case .captions(let box): box.value.applyingForward(to: &project.captions)
            }
        }

        func applyBackward(to project: inout RecordingProject) {
            switch self {
            case .showsCursor(let old, _): project.showsCursor = old
            case .cursorScale(let old, _): project.cursorScale = old
            case .videoDuration(let old, _): project.videoDuration = old
            case .hidesIdleCursor(let old, _): project.hidesIdleCursor = old
            case .motionBlur(let old, _): project.motionBlur = old
            case .normalizeAudio(let old, _): project.normalizeAudio = old
            case .ownsSourceFile(let old, _): project.ownsSourceFile = old
            case .createdAt(let old, _): project.createdAt = old

            case .backgroundEnabled(let old, _): project.backgroundStyle.enabled = old
            case .backgroundColorType(let old, _): project.backgroundStyle.colorType = old
            case .backgroundGradientAngle(let old, _): project.backgroundStyle.gradientAngle = old
            case .backgroundPadding(let old, _): project.backgroundStyle.padding = old
            case .backgroundCornerRadius(let old, _): project.backgroundStyle.cornerRadius = old
            case .backgroundShadowEnabled(let old, _): project.backgroundStyle.shadowEnabled = old
            case .backgroundShadowRadius(let old, _): project.backgroundStyle.shadowRadius = old
            case .backgroundShadowOpacity(let old, _): project.backgroundStyle.shadowOpacity = old
            case .backgroundAspectRatio(let old, _): project.backgroundStyle.aspectRatio = old

            case .id(let box): project.id = box.old
            case .sourceVideoURL(let box): project.sourceVideoURL = box.old
            case .cursorTelemetryURL(let box): project.cursorTelemetryURL = box.old
            case .cameraVideoURL(let box): project.cameraVideoURL = box.old
            case .videoSize(let box): project.videoSize = box.old
            case .recordingAreaSize(let box): project.recordingAreaSize = box.old
            case .backgroundSolidColor(let box): project.backgroundStyle.solidColor = box.old
            case .backgroundGradientFrom(let box): project.backgroundStyle.gradientFrom = box.old
            case .backgroundGradientTo(let box): project.backgroundStyle.gradientTo = box.old
            case .cursorSmoothing(let box): project.cursorSmoothing = box.old
            case .cropRect(let box): project.cropRect = box.old
            case .aspectRatio(let box): project.aspectRatio = box.old
            case .deviceFrame(let box): project.deviceFrame = box.old
            case .cursorStyle(let box): project.cursorStyle = box.old
            case .audioMix(let box): project.audioMix = box.old
            case .subtitleStyle(let box): project.subtitleStyle = box.old
            case .cameraOverlay(let box): project.cameraOverlay = box.old
            case .keystrokeOverlay(let box): project.keystrokeOverlay = box.old
            case .captionStyle(let box): project.captionStyle = box.old

            case .trimRegions(let box): box.value.applyingBackward(to: &project.trimRegions)
            case .effectSegments(let box): box.value.applyingBackward(to: &project.effectSegments)
            case .markers(let box): box.value.applyingBackward(to: &project.markers)
            case .speedSegments(let box): box.value.applyingBackward(to: &project.speedSegments)
            case .freezeFrameSegments(let box): box.value.applyingBackward(to: &project.freezeFrameSegments)
            case .subtitleCues(let box): box.value.applyingBackward(to: &project.subtitleCues)
            case .audioTracks(let box): box.value.applyingBackward(to: &project.audioTracks)
            case .captions(let box): box.value.applyingBackward(to: &project.captions)
            }
        }

        func inverted() -> FieldChange {
            switch self {
            case .showsCursor(let o, let n): return .showsCursor(old: n, new: o)
            case .cursorScale(let o, let n): return .cursorScale(old: n, new: o)
            case .videoDuration(let o, let n): return .videoDuration(old: n, new: o)
            case .hidesIdleCursor(let o, let n): return .hidesIdleCursor(old: n, new: o)
            case .motionBlur(let o, let n): return .motionBlur(old: n, new: o)
            case .normalizeAudio(let o, let n): return .normalizeAudio(old: n, new: o)
            case .ownsSourceFile(let o, let n): return .ownsSourceFile(old: n, new: o)
            case .createdAt(let o, let n): return .createdAt(old: n, new: o)

            case .backgroundEnabled(let o, let n): return .backgroundEnabled(old: n, new: o)
            case .backgroundColorType(let o, let n): return .backgroundColorType(old: n, new: o)
            case .backgroundGradientAngle(let o, let n): return .backgroundGradientAngle(old: n, new: o)
            case .backgroundPadding(let o, let n): return .backgroundPadding(old: n, new: o)
            case .backgroundCornerRadius(let o, let n): return .backgroundCornerRadius(old: n, new: o)
            case .backgroundShadowEnabled(let o, let n): return .backgroundShadowEnabled(old: n, new: o)
            case .backgroundShadowRadius(let o, let n): return .backgroundShadowRadius(old: n, new: o)
            case .backgroundShadowOpacity(let o, let n): return .backgroundShadowOpacity(old: n, new: o)
            case .backgroundAspectRatio(let o, let n): return .backgroundAspectRatio(old: n, new: o)

            case .id(let box): return .id(box.inverted)
            case .sourceVideoURL(let box): return .sourceVideoURL(box.inverted)
            case .cursorTelemetryURL(let box): return .cursorTelemetryURL(box.inverted)
            case .cameraVideoURL(let box): return .cameraVideoURL(box.inverted)
            case .videoSize(let box): return .videoSize(box.inverted)
            case .recordingAreaSize(let box): return .recordingAreaSize(box.inverted)
            case .backgroundSolidColor(let box): return .backgroundSolidColor(box.inverted)
            case .backgroundGradientFrom(let box): return .backgroundGradientFrom(box.inverted)
            case .backgroundGradientTo(let box): return .backgroundGradientTo(box.inverted)
            case .cursorSmoothing(let box): return .cursorSmoothing(box.inverted)
            case .cropRect(let box): return .cropRect(box.inverted)
            case .aspectRatio(let box): return .aspectRatio(box.inverted)
            case .deviceFrame(let box): return .deviceFrame(box.inverted)
            case .cursorStyle(let box): return .cursorStyle(box.inverted)
            case .audioMix(let box): return .audioMix(box.inverted)
            case .subtitleStyle(let box): return .subtitleStyle(box.inverted)
            case .cameraOverlay(let box): return .cameraOverlay(box.inverted)
            case .keystrokeOverlay(let box): return .keystrokeOverlay(box.inverted)
            case .captionStyle(let box): return .captionStyle(box.inverted)

            case .trimRegions(let box): return .trimRegions(DeltaBox(box.value.inverted()))
            case .effectSegments(let box): return .effectSegments(DeltaBox(box.value.inverted()))
            case .markers(let box): return .markers(DeltaBox(box.value.inverted()))
            case .speedSegments(let box): return .speedSegments(DeltaBox(box.value.inverted()))
            case .freezeFrameSegments(let box): return .freezeFrameSegments(DeltaBox(box.value.inverted()))
            case .subtitleCues(let box): return .subtitleCues(DeltaBox(box.value.inverted()))
            case .audioTracks(let box): return .audioTracks(DeltaBox(box.value.inverted()))
            case .captions(let box): return .captions(DeltaBox(box.value.inverted()))
            }
        }

        var estimatedHeapBytes: Int {
            switch self {
            case .showsCursor, .cursorScale, .videoDuration, .hidesIdleCursor, .motionBlur,
                 .normalizeAudio, .ownsSourceFile, .createdAt,
                 .backgroundEnabled, .backgroundColorType, .backgroundGradientAngle,
                 .backgroundPadding, .backgroundCornerRadius, .backgroundShadowEnabled,
                 .backgroundShadowRadius, .backgroundShadowOpacity, .backgroundAspectRatio:
                return 0
            case .id: return 16 + MemoryLayout<UUID>.stride * 2
            case .sourceVideoURL: return 16 + MemoryLayout<URL>.stride * 2
            case .cursorTelemetryURL: return 16 + MemoryLayout<URL?>.stride * 2
            case .cameraVideoURL: return 16 + MemoryLayout<URL?>.stride * 2
            case .videoSize: return 16 + MemoryLayout<CGSize>.stride * 2
            case .recordingAreaSize: return 16 + MemoryLayout<CGSize>.stride * 2
            case .backgroundSolidColor: return 16 + MemoryLayout<CodableColor>.stride * 2
            case .backgroundGradientFrom: return 16 + MemoryLayout<CodableColor>.stride * 2
            case .backgroundGradientTo: return 16 + MemoryLayout<CodableColor>.stride * 2
            case .cursorSmoothing: return 16 + MemoryLayout<CursorSmoothingConfig>.stride * 2
            case .cropRect: return 16 + MemoryLayout<NormalizedRect?>.stride * 2
            case .aspectRatio: return 16 + MemoryLayout<CanvasAspectRatio>.stride * 2
            case .deviceFrame: return 16 + MemoryLayout<DeviceFrameStyle>.stride * 2
            case .cursorStyle: return 16 + MemoryLayout<CursorStyleConfig>.stride * 2
            case .audioMix: return 16 + MemoryLayout<AudioMixSettings>.stride * 2
            case .subtitleStyle: return 16 + MemoryLayout<SubtitleStyle>.stride * 2
            case .cameraOverlay: return 16 + MemoryLayout<CameraOverlayStyle>.stride * 2
            case .keystrokeOverlay: return 16 + MemoryLayout<KeystrokeOverlayStyle>.stride * 2
            case .captionStyle: return 16 + MemoryLayout<CaptionStyle>.stride * 2

            case .trimRegions(let box): return 16 + box.value.estimatedRetainedBytes
            case .effectSegments(let box): return 16 + box.value.estimatedRetainedBytes
            case .markers(let box): return 16 + box.value.estimatedRetainedBytes
            case .speedSegments(let box): return 16 + box.value.estimatedRetainedBytes
            case .freezeFrameSegments(let box): return 16 + box.value.estimatedRetainedBytes
            case .subtitleCues(let box): return 16 + box.value.estimatedRetainedBytes
            case .audioTracks(let box): return 16 + box.value.estimatedRetainedBytes
            case .captions(let box): return 16 + box.value.estimatedRetainedBytes
            }
        }
    }

    private enum Storage: Sendable, Equatable {
        case empty
        case single(FieldChange)
        case multiple([FieldChange])
    }

    private let storage: Storage

    public static let empty = ProjectDelta(storage: .empty)

    private init(storage: Storage) {
        self.storage = storage
    }

    /// Whether no fields differ between the two states.
    public var isEmpty: Bool {
        if case .empty = storage { return true }
        return false
    }

    /// Number of field-level changes recorded in this delta.
    public var changeCount: Int {
        switch storage {
        case .empty: return 0
        case .single: return 1
        case .multiple(let list): return list.count
        }
    }

    /// Bitmask of logical project domains touched by this delta.
    public var changedSections: ProjectSection {
        switch storage {
        case .empty:
            return []
        case .single(let change):
            return change.section
        case .multiple(let list):
            var result: ProjectSection = []
            for change in list {
                result.insert(change.section)
            }
            return result
        }
    }

    /// Approximate bytes retained exclusively by this delta (inline struct footprint + boxed payloads).
    public var estimatedRetainedBytes: Int {
        switch storage {
        case .empty:
            return MemoryLayout<ProjectDelta>.stride
        case .single(let change):
            return MemoryLayout<ProjectDelta>.stride + change.estimatedHeapBytes
        case .multiple(let list):
            var total = MemoryLayout<ProjectDelta>.stride + 32 + list.count * MemoryLayout<FieldChange>.stride
            for change in list {
                total += change.estimatedHeapBytes
            }
            return total
        }
    }

    /// Fast O(1)-for-unchanged-arrays structural equality check using CoW array buffer pointers.
    public static func isIdentical(_ lhs: RecordingProject, _ rhs: RecordingProject) -> Bool {
        if lhs.backgroundStyle != rhs.backgroundStyle { return false }
        if lhs.showsCursor != rhs.showsCursor { return false }
        if lhs.cursorScale != rhs.cursorScale { return false }
        if lhs.videoDuration != rhs.videoDuration { return false }
        if lhs.hidesIdleCursor != rhs.hidesIdleCursor { return false }
        if lhs.motionBlur != rhs.motionBlur { return false }
        if lhs.normalizeAudio != rhs.normalizeAudio { return false }
        if lhs.ownsSourceFile != rhs.ownsSourceFile { return false }
        if lhs.aspectRatio != rhs.aspectRatio { return false }
        if lhs.cropRect != rhs.cropRect { return false }
        if lhs.videoSize != rhs.videoSize { return false }
        if lhs.recordingAreaSize != rhs.recordingAreaSize { return false }
        if lhs.cursorSmoothing != rhs.cursorSmoothing { return false }
        if lhs.deviceFrame != rhs.deviceFrame { return false }
        if lhs.cursorStyle != rhs.cursorStyle { return false }
        if lhs.audioMix != rhs.audioMix { return false }
        if lhs.subtitleStyle != rhs.subtitleStyle { return false }
        if lhs.cameraOverlay != rhs.cameraOverlay { return false }
        if lhs.keystrokeOverlay != rhs.keystrokeOverlay { return false }
        if lhs.captionStyle != rhs.captionStyle { return false }
        if lhs.id != rhs.id { return false }
        if lhs.createdAt != rhs.createdAt { return false }
        if lhs.sourceVideoURL != rhs.sourceVideoURL { return false }
        if lhs.cursorTelemetryURL != rhs.cursorTelemetryURL { return false }
        if lhs.cameraVideoURL != rhs.cameraVideoURL { return false }

        if !RecordingProject.arraysShareStorage(lhs.trimRegions, rhs.trimRegions) && lhs.trimRegions != rhs.trimRegions { return false }
        if !RecordingProject.arraysShareStorage(lhs.effectSegments, rhs.effectSegments) && lhs.effectSegments != rhs.effectSegments { return false }
        if !RecordingProject.arraysShareStorage(lhs.markers, rhs.markers) && lhs.markers != rhs.markers { return false }
        if !RecordingProject.arraysShareStorage(lhs.speedSegments, rhs.speedSegments) && lhs.speedSegments != rhs.speedSegments { return false }
        if !RecordingProject.arraysShareStorage(lhs.freezeFrameSegments, rhs.freezeFrameSegments) && lhs.freezeFrameSegments != rhs.freezeFrameSegments { return false }
        if !RecordingProject.arraysShareStorage(lhs.subtitleCues, rhs.subtitleCues) && lhs.subtitleCues != rhs.subtitleCues { return false }
        if !RecordingProject.arraysShareStorage(lhs.audioTracks, rhs.audioTracks) && lhs.audioTracks != rhs.audioTracks { return false }
        if !RecordingProject.arraysShareStorage(lhs.captions, rhs.captions) && lhs.captions != rhs.captions { return false }

        return true
    }

    /// Computes the exact structural delta transforming `old` into `new`.
    ///
    /// Unchanged arrays are skipped in O(1) via CoW storage-pointer checks.
    public static func diff(from old: RecordingProject, to new: RecordingProject) -> ProjectDelta {
        var first: FieldChange?
        var rest: [FieldChange]?

        @inline(__always)
        func append(_ change: FieldChange) {
            if first == nil {
                first = change
            } else {
                if rest == nil {
                    var list: [FieldChange] = []
                    list.reserveCapacity(4)
                    list.append(first!)
                    list.append(change)
                    rest = list
                } else {
                    rest!.append(change)
                }
            }
        }

        // 1. Metadata & media URLs
        if old.id != new.id { append(.id(DeltaPairBox(old: old.id, new: new.id))) }
        if old.sourceVideoURL != new.sourceVideoURL {
            append(.sourceVideoURL(DeltaPairBox(old: old.sourceVideoURL, new: new.sourceVideoURL)))
        }
        if old.cursorTelemetryURL != new.cursorTelemetryURL {
            append(.cursorTelemetryURL(DeltaPairBox(old: old.cursorTelemetryURL, new: new.cursorTelemetryURL)))
        }
        if old.cameraVideoURL != new.cameraVideoURL {
            append(.cameraVideoURL(DeltaPairBox(old: old.cameraVideoURL, new: new.cameraVideoURL)))
        }
        if old.createdAt != new.createdAt {
            append(.createdAt(old: old.createdAt, new: new.createdAt))
        }
        if old.ownsSourceFile != new.ownsSourceFile {
            append(.ownsSourceFile(old: old.ownsSourceFile, new: new.ownsSourceFile))
        }

        // 2. Canvas & BackgroundStyle (sub-field granularity)
        if old.backgroundStyle != new.backgroundStyle {
            let ob = old.backgroundStyle
            let nb = new.backgroundStyle
            if ob.enabled != nb.enabled { append(.backgroundEnabled(old: ob.enabled, new: nb.enabled)) }
            if ob.colorType != nb.colorType { append(.backgroundColorType(old: ob.colorType, new: nb.colorType)) }
            if ob.solidColor != nb.solidColor {
                append(.backgroundSolidColor(DeltaPairBox(old: ob.solidColor, new: nb.solidColor)))
            }
            if ob.gradientFrom != nb.gradientFrom {
                append(.backgroundGradientFrom(DeltaPairBox(old: ob.gradientFrom, new: nb.gradientFrom)))
            }
            if ob.gradientTo != nb.gradientTo {
                append(.backgroundGradientTo(DeltaPairBox(old: ob.gradientTo, new: nb.gradientTo)))
            }
            if ob.gradientAngle != nb.gradientAngle {
                append(.backgroundGradientAngle(old: ob.gradientAngle, new: nb.gradientAngle))
            }
            if ob.padding != nb.padding { append(.backgroundPadding(old: ob.padding, new: nb.padding)) }
            if ob.cornerRadius != nb.cornerRadius {
                append(.backgroundCornerRadius(old: ob.cornerRadius, new: nb.cornerRadius))
            }
            if ob.shadowEnabled != nb.shadowEnabled {
                append(.backgroundShadowEnabled(old: ob.shadowEnabled, new: nb.shadowEnabled))
            }
            if ob.shadowRadius != nb.shadowRadius {
                append(.backgroundShadowRadius(old: ob.shadowRadius, new: nb.shadowRadius))
            }
            if ob.shadowOpacity != nb.shadowOpacity {
                append(.backgroundShadowOpacity(old: ob.shadowOpacity, new: nb.shadowOpacity))
            }
            if ob.aspectRatio != nb.aspectRatio {
                append(.backgroundAspectRatio(old: ob.aspectRatio, new: nb.aspectRatio))
            }
        }
        if old.videoSize != new.videoSize {
            append(.videoSize(DeltaPairBox(old: old.videoSize, new: new.videoSize)))
        }
        if old.recordingAreaSize != new.recordingAreaSize {
            append(.recordingAreaSize(DeltaPairBox(old: old.recordingAreaSize, new: new.recordingAreaSize)))
        }
        if old.cropRect != new.cropRect {
            append(.cropRect(DeltaPairBox(old: old.cropRect, new: new.cropRect)))
        }
        if old.aspectRatio != new.aspectRatio {
            append(.aspectRatio(DeltaPairBox(old: old.aspectRatio, new: new.aspectRatio)))
        }
        if old.deviceFrame != new.deviceFrame {
            append(.deviceFrame(DeltaPairBox(old: old.deviceFrame, new: new.deviceFrame)))
        }
        if old.motionBlur != new.motionBlur {
            append(.motionBlur(old: old.motionBlur, new: new.motionBlur))
        }

        // 3. Cursor
        if old.showsCursor != new.showsCursor {
            append(.showsCursor(old: old.showsCursor, new: new.showsCursor))
        }
        if old.cursorScale != new.cursorScale {
            append(.cursorScale(old: old.cursorScale, new: new.cursorScale))
        }
        if old.cursorSmoothing != new.cursorSmoothing {
            append(.cursorSmoothing(DeltaPairBox(old: old.cursorSmoothing, new: new.cursorSmoothing)))
        }
        if old.hidesIdleCursor != new.hidesIdleCursor {
            append(.hidesIdleCursor(old: old.hidesIdleCursor, new: new.hidesIdleCursor))
        }
        if old.cursorStyle != new.cursorStyle {
            append(.cursorStyle(DeltaPairBox(old: old.cursorStyle, new: new.cursorStyle)))
        }

        // 4. Camera & Keystrokes & Audio/Caption Styles
        if old.cameraOverlay != new.cameraOverlay {
            append(.cameraOverlay(DeltaPairBox(old: old.cameraOverlay, new: new.cameraOverlay)))
        }
        if old.keystrokeOverlay != new.keystrokeOverlay {
            append(.keystrokeOverlay(DeltaPairBox(old: old.keystrokeOverlay, new: new.keystrokeOverlay)))
        }
        if old.audioMix != new.audioMix {
            append(.audioMix(DeltaPairBox(old: old.audioMix, new: new.audioMix)))
        }
        if old.normalizeAudio != new.normalizeAudio {
            append(.normalizeAudio(old: old.normalizeAudio, new: new.normalizeAudio))
        }
        if old.subtitleStyle != new.subtitleStyle {
            append(.subtitleStyle(DeltaPairBox(old: old.subtitleStyle, new: new.subtitleStyle)))
        }
        if old.captionStyle != new.captionStyle {
            append(.captionStyle(DeltaPairBox(old: old.captionStyle, new: new.captionStyle)))
        }

        // 5. Timeline duration & CoW-guarded array patches
        if old.videoDuration != new.videoDuration {
            append(.videoDuration(old: old.videoDuration, new: new.videoDuration))
        }
        if let patch = ArraySlicePatch.diff(from: old.trimRegions, to: new.trimRegions) {
            append(.trimRegions(DeltaBox(patch)))
        }
        if let patch = ArraySlicePatch.diff(from: old.effectSegments, to: new.effectSegments) {
            append(.effectSegments(DeltaBox(patch)))
        }
        if let patch = ArraySlicePatch.diff(from: old.markers, to: new.markers) {
            append(.markers(DeltaBox(patch)))
        }
        if let patch = ArraySlicePatch.diff(from: old.speedSegments, to: new.speedSegments) {
            append(.speedSegments(DeltaBox(patch)))
        }
        if let patch = ArraySlicePatch.diff(from: old.freezeFrameSegments, to: new.freezeFrameSegments) {
            append(.freezeFrameSegments(DeltaBox(patch)))
        }
        if let patch = ArraySlicePatch.diff(from: old.subtitleCues, to: new.subtitleCues) {
            append(.subtitleCues(DeltaBox(patch)))
        }
        if let patch = ArraySlicePatch.diff(from: old.audioTracks, to: new.audioTracks) {
            append(.audioTracks(DeltaBox(patch)))
        }
        if let patch = ArraySlicePatch.diff(from: old.captions, to: new.captions) {
            append(.captions(DeltaBox(patch)))
        }

        if let rest {
            return ProjectDelta(storage: .multiple(rest))
        }
        if let first {
            return ProjectDelta(storage: .single(first))
        }
        return .empty
    }

    /// Returns a copy of `project` with all forward (`old -> new`) changes applied.
    public func applyingForward(to project: RecordingProject) -> RecordingProject {
        switch storage {
        case .empty:
            return project
        case .single(let change):
            var result = project
            change.applyForward(to: &result)
            return result
        case .multiple(let list):
            var result = project
            for change in list {
                change.applyForward(to: &result)
            }
            return result
        }
    }

    /// Returns a copy of `project` with all inverse (`new -> old`) changes applied.
    public func applyingBackward(to project: RecordingProject) -> RecordingProject {
        switch storage {
        case .empty:
            return project
        case .single(let change):
            var result = project
            change.applyBackward(to: &result)
            return result
        case .multiple(let list):
            var result = project
            for change in list.reversed() {
                change.applyBackward(to: &result)
            }
            return result
        }
    }

    /// Returns a delta representing the inverse transition (`new -> old`).
    public func inverted() -> ProjectDelta {
        switch storage {
        case .empty:
            return .empty
        case .single(let change):
            return ProjectDelta(storage: .single(change.inverted()))
        case .multiple(let list):
            return ProjectDelta(storage: .multiple(list.reversed().map { $0.inverted() }))
        }
    }
}

// MARK: - ProjectUndoStack

/// Bounded structural-delta undo/redo stack for `RecordingProject`.
///
/// Stores compact field-level `ProjectDelta` patches instead of 60 full `RecordingProject` value
/// snapshots, using O(1) CoW storage-identity checks for unchanged arrays and minimal subrange
/// patches for mutated arrays.
///
/// Supports drag-gesture coalescing (`beginCoalescedEdit(_:)` / `commitCoalescedEdit(changed:)`
/// or `commitCoalescedEdit(current:)`) so continuous slider/handle drags collapse into a single
/// undoable step.
public struct ProjectUndoStack: Sendable {
    /// Default maximum number of retained undo entries.
    public static let defaultCapacity: Int = 60

    /// Maximum number of retained undo entries.
    public let capacity: Int

    /// Compacted structural deltas (`before -> after`), oldest first.
    private var undoDeltas: [ProjectDelta]
    /// At most one pending pre-mutation snapshot recorded via `recordBeforeMutation(_:)` whose
    /// post-mutation state has not yet been observed. Automatically compacted into `undoDeltas`
    /// on the next edit, coalesced-edit start, or undo.
    ///
    /// Invariant: whenever `pendingUndoSnapshot != nil`, `redoDeltas` is empty.
    private var pendingUndoSnapshot: RecordingProject?
    /// Compacted structural deltas (`before -> after`) available for redo, next-to-redo last.
    private var redoDeltas: [ProjectDelta]
    private var isCoalescingEdit: Bool
    private var coalescingBaseline: RecordingProject?

    /// Creates an empty undo stack with the given entry capacity (defaults to 60).
    public init(capacity: Int = ProjectUndoStack.defaultCapacity) {
        self.capacity = max(1, capacity)
        self.undoDeltas = []
        self.pendingUndoSnapshot = nil
        self.redoDeltas = []
        self.isCoalescingEdit = false
        self.coalescingBaseline = nil
    }

    /// Whether an undo step is available.
    public var canUndo: Bool {
        !undoDeltas.isEmpty
            || pendingUndoSnapshot != nil
            || (isCoalescingEdit && coalescingBaseline != nil)
    }

    /// Whether a redo step is available.
    public var canRedo: Bool {
        !redoDeltas.isEmpty
    }

    /// Whether a coalesced edit transaction (e.g. an active drag gesture) is currently open.
    public var isCoalescing: Bool {
        isCoalescingEdit
    }

    /// Total number of recorded undo entries (compacted deltas + any pending pre-mutation snapshot).
    public var undoCount: Int {
        undoDeltas.count + (pendingUndoSnapshot != nil ? 1 : 0)
    }

    /// Number of redo delta entries currently retained.
    public var redoCount: Int {
        redoDeltas.count
    }

    /// Whether a pre-mutation tip snapshot is waiting to be compacted into a `ProjectDelta`.
    public var hasPendingSnapshot: Bool {
        pendingUndoSnapshot != nil
    }

    /// All compacted undo deltas currently retained (oldest first).
    public var retainedUndoDeltas: [ProjectDelta] {
        undoDeltas
    }

    /// All compacted redo deltas currently retained (next-to-redo last).
    public var retainedRedoDeltas: [ProjectDelta] {
        redoDeltas
    }

    /// The most recently compacted undo delta, if any.
    public var lastUndoDelta: ProjectDelta? {
        undoDeltas.last
    }

    /// The next redo delta to be applied, if any.
    public var lastRedoDelta: ProjectDelta? {
        redoDeltas.last
    }

    /// Approximate bytes retained by all compacted deltas currently stored in the stack.
    public var estimatedRetainedDeltaBytes: Int {
        let undoBytes = undoDeltas.reduce(0) { $0 + $1.estimatedRetainedBytes }
        let redoBytes = redoDeltas.reduce(0) { $0 + $1.estimatedRetainedBytes }
        return undoBytes + redoBytes
    }

    /// Records the state *before* a discrete edit mutates the project.
    /// Compacts any previously pending snapshot into a minimal `ProjectDelta` before storing the
    /// new tip. Ignored while a coalesced edit transaction is active.
    public mutating func recordBeforeMutation(_ previousProject: RecordingProject) {
        guard !isCoalescingEdit else { return }
        pushUndoSnapshot(previousProject)
        redoDeltas.removeAll()
    }

    /// Records a pre-computed `ProjectDelta` (`previous -> current`) directly with zero retained
    /// full project snapshots. Ignored when no fields changed or while a coalesced edit is active.
    public mutating func recordDelta(from previousProject: RecordingProject, to currentProject: RecordingProject) {
        guard !isCoalescingEdit else { return }
        let delta = ProjectDelta.diff(from: previousProject, to: currentProject)
        guard !delta.isEmpty else { return }
        if let pending = pendingUndoSnapshot {
            pendingUndoSnapshot = nil
            let pendingDelta = ProjectDelta.diff(from: pending, to: previousProject)
            if !pendingDelta.isEmpty {
                appendUndoDelta(pendingDelta)
            }
        }
        appendUndoDelta(delta)
        redoDeltas.removeAll()
    }

    /// Records a pre-computed `ProjectDelta` directly when non-empty, compacting any pending
    /// pre-mutation snapshot against `previousProject` first. Ignored when `delta.isEmpty` or
    /// while a coalesced edit transaction is active.
    public mutating func recordDelta(_ delta: ProjectDelta, previousProject: RecordingProject) {
        guard !isCoalescingEdit, !delta.isEmpty else { return }
        if let pending = pendingUndoSnapshot {
            pendingUndoSnapshot = nil
            let pendingDelta = ProjectDelta.diff(from: pending, to: previousProject)
            if !pendingDelta.isEmpty {
                appendUndoDelta(pendingDelta)
            }
        }
        appendUndoDelta(delta)
        redoDeltas.removeAll()
    }

    /// Begins a coalesced edit transaction capturing an explicit pre-edit `baseline` snapshot.
    /// Subsequent `recordBeforeMutation` calls are ignored until `commitCoalescedEdit`.
    public mutating func beginCoalescedEdit(_ baseline: RecordingProject) {
        guard !isCoalescingEdit else { return }
        // Compact any prior pending pre-mutation snapshot against `baseline` immediately so
        // we never hold two full snapshots simultaneously.
        if let pending = pendingUndoSnapshot {
            pendingUndoSnapshot = nil
            let pendingDelta = ProjectDelta.diff(from: pending, to: baseline)
            if !pendingDelta.isEmpty {
                appendUndoDelta(pendingDelta)
            }
        }
        isCoalescingEdit = true
        coalescingBaseline = baseline
    }

    /// Finalizes an active coalesced edit started with `beginCoalescedEdit(_:)`.
    /// When `changed` is `true`, pushes the captured baseline as a single undo step and clears redo history.
    /// When `changed` is `false`, discards the coalesced edit without pushing an undo entry.
    public mutating func commitCoalescedEdit(changed: Bool = true) {
        guard isCoalescingEdit else { return }
        let baseline = coalescingBaseline
        isCoalescingEdit = false
        coalescingBaseline = nil

        if changed, let baseline {
            pushUndoSnapshot(baseline)
            redoDeltas.removeAll()
        }
    }

    /// Finalizes an active coalesced edit directly into a compact `ProjectDelta` by diffing the
    /// captured baseline against `currentProject`. Retains zero full snapshots on completion.
    /// Does nothing and preserves redo history when no fields changed.
    @discardableResult
    public mutating func commitCoalescedEdit(current currentProject: RecordingProject) -> ProjectDelta? {
        guard isCoalescingEdit else { return nil }
        let baseline = coalescingBaseline
        isCoalescingEdit = false
        coalescingBaseline = nil

        guard let baseline else { return nil }
        let delta = ProjectDelta.diff(from: baseline, to: currentProject)
        guard !delta.isEmpty else { return nil }
        appendUndoDelta(delta)
        redoDeltas.removeAll()
        return delta
    }

    /// Aborts an active coalesced edit and returns the pre-edit baseline snapshot without
    /// modifying the undo or redo stacks.
    @discardableResult
    public mutating func cancelCoalescedEdit() -> RecordingProject? {
        guard isCoalescingEdit else { return nil }
        let baseline = coalescingBaseline
        isCoalescingEdit = false
        coalescingBaseline = nil
        return baseline
    }

    /// Steps backward one edit using an externally managed `current` project state,
    /// pushing a compact delta onto the redo stack and returning the restored project.
    @discardableResult
    public mutating func undo(current currentProject: RecordingProject) -> RecordingProject? {
        undoWithDelta(current: currentProject)?.project
    }

    /// Steps backward one edit, invoking `reconcile` on the restored project *before* recording
    /// the inverse redo delta so out-of-band state adjustments (such as asynchronously loaded
    /// `audioTracks`) never drift from the stored redo patch.
    @discardableResult
    public mutating func undo(
        current currentProject: RecordingProject,
        reconciling reconcile: (inout RecordingProject) -> Void
    ) -> RecordingProject? {
        undoWithDelta(current: currentProject, reconciling: reconcile)?.project
    }

    /// Steps backward one edit and returns both the restored project and the `ProjectDelta`
    /// (`restored -> currentProject`) that was undone.
    @discardableResult
    public mutating func undoWithDelta(
        current currentProject: RecordingProject
    ) -> (project: RecordingProject, delta: ProjectDelta)? {
        undoWithDeltaImpl(current: currentProject, hasReconciler: false, reconcile: { _ in })
    }

    /// Steps backward one edit, reconciling `restored` before recording the inverse redo delta,
    /// and returns both the reconciled project and the effective `ProjectDelta`.
    @discardableResult
    public mutating func undoWithDelta(
        current currentProject: RecordingProject,
        reconciling reconcile: (inout RecordingProject) -> Void
    ) -> (project: RecordingProject, delta: ProjectDelta)? {
        undoWithDeltaImpl(current: currentProject, hasReconciler: true, reconcile: reconcile)
    }

    private mutating func undoWithDeltaImpl(
        current currentProject: RecordingProject,
        hasReconciler: Bool,
        reconcile: (inout RecordingProject) -> Void
    ) -> (project: RecordingProject, delta: ProjectDelta)? {
        if isCoalescingEdit {
            isCoalescingEdit = false
            let baseline = coalescingBaseline
            coalescingBaseline = nil
            if let baseline {
                var restored = baseline
                if hasReconciler { reconcile(&restored) }
                let delta = ProjectDelta.diff(from: restored, to: currentProject)
                if !delta.isEmpty {
                    redoDeltas = [delta]
                    return (restored, delta)
                }
            }
        }
        if let pending = pendingUndoSnapshot {
            pendingUndoSnapshot = nil
            var restored = pending
            if hasReconciler { reconcile(&restored) }
            let delta = ProjectDelta.diff(from: restored, to: currentProject)
            redoDeltas.append(delta)
            return (restored, delta)
        }
        guard let delta = undoDeltas.popLast() else {
            return nil
        }
        let rawRestored = delta.applyingBackward(to: currentProject)
        var restored = rawRestored
        if hasReconciler {
            reconcile(&restored)
            let redoDelta = ProjectDelta.isIdentical(rawRestored, restored)
                ? delta
                : ProjectDelta.diff(from: restored, to: currentProject)
            redoDeltas.append(redoDelta)
            return (restored, redoDelta)
        }
        redoDeltas.append(delta)
        return (restored, delta)
    }

    /// Steps forward one edit using an externally managed `current` project state,
    /// pushing the compact delta onto the undo stack and returning the restored project.
    @discardableResult
    public mutating func redo(current currentProject: RecordingProject) -> RecordingProject? {
        redoWithDelta(current: currentProject)?.project
    }

    /// Steps forward one edit, invoking `reconcile` on the restored project *before* recording
    /// the undo delta so out-of-band state adjustments stay consistent with stored deltas.
    @discardableResult
    public mutating func redo(
        current currentProject: RecordingProject,
        reconciling reconcile: (inout RecordingProject) -> Void
    ) -> RecordingProject? {
        redoWithDelta(current: currentProject, reconciling: reconcile)?.project
    }

    /// Steps forward one edit and returns both the restored project and the `ProjectDelta`
    /// (`currentProject -> restored`) that was re-applied.
    @discardableResult
    public mutating func redoWithDelta(
        current currentProject: RecordingProject
    ) -> (project: RecordingProject, delta: ProjectDelta)? {
        redoWithDeltaImpl(current: currentProject, hasReconciler: false, reconcile: { _ in })
    }

    /// Steps forward one edit, reconciling `restored` before recording the undo delta,
    /// and returns both the reconciled project and the effective `ProjectDelta`.
    @discardableResult
    public mutating func redoWithDelta(
        current currentProject: RecordingProject,
        reconciling reconcile: (inout RecordingProject) -> Void
    ) -> (project: RecordingProject, delta: ProjectDelta)? {
        redoWithDeltaImpl(current: currentProject, hasReconciler: true, reconcile: reconcile)
    }

    private mutating func redoWithDeltaImpl(
        current currentProject: RecordingProject,
        hasReconciler: Bool,
        reconcile: (inout RecordingProject) -> Void
    ) -> (project: RecordingProject, delta: ProjectDelta)? {
        let coalescedBaseline: RecordingProject? = isCoalescingEdit ? cancelCoalescedEdit() : nil
        guard let delta = redoDeltas.popLast() else {
            return nil
        }
        let baseProject = coalescedBaseline ?? currentProject
        let rawRestored = delta.applyingForward(to: baseProject)
        var restored = rawRestored
        if hasReconciler {
            reconcile(&restored)
        }

        let divergedFromBaseline = coalescedBaseline != nil
            && !ProjectDelta.isIdentical(baseProject, currentProject)

        // When redo interrupts a diverged coalesced drag, re-anchor the previous undo delta
        // from `baseProject` to `currentProject` so subsequent undos telescope cleanly through
        // `restored -> currentProject -> prevProject` without leaking partial drag edits.
        if divergedFromBaseline, let lastUndo = undoDeltas.popLast() {
            let prevProject = lastUndo.applyingBackward(to: baseProject)
            let bridged = ProjectDelta.diff(from: prevProject, to: currentProject)
            if !bridged.isEmpty {
                undoDeltas.append(bridged)
            }
        }

        let undoDelta: ProjectDelta
        if !divergedFromBaseline && (!hasReconciler || ProjectDelta.isIdentical(rawRestored, restored)) {
            undoDelta = delta
        } else {
            undoDelta = ProjectDelta.diff(from: currentProject, to: restored)
        }
        if !undoDelta.isEmpty {
            appendUndoDelta(undoDelta)
        }
        return (restored, undoDelta)
    }

    // MARK: - Private Stack Management

    private mutating func pushUndoSnapshot(_ snapshot: RecordingProject) {
        if let previousPending = pendingUndoSnapshot {
            let delta = ProjectDelta.diff(from: previousPending, to: snapshot)
            if !delta.isEmpty {
                undoDeltas.append(delta)
            }
        }
        pendingUndoSnapshot = snapshot
        enforceCapacity()
    }

    private mutating func appendUndoDelta(_ delta: ProjectDelta) {
        undoDeltas.append(delta)
        enforceCapacity()
    }

    private mutating func enforceCapacity() {
        let total = undoDeltas.count + (pendingUndoSnapshot != nil ? 1 : 0)
        if total > capacity {
            let excess = total - capacity
            if excess >= undoDeltas.count {
                undoDeltas.removeAll(keepingCapacity: true)
            } else {
                undoDeltas.removeFirst(excess)
            }
        }
    }
}
