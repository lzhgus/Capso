// Packages/EditorKit/Sources/EditorKit/ProjectUndoStack.swift

import Foundation

// MARK: - Compact Array Patch

/// Minimal contiguous prefix/suffix diff between two `Array` snapshots.
///
/// Used internally by `ProjectUndoStack` for large timeline arrays (`subtitleCues`, `captions`)
/// so localized edits (e.g., editing 1 cue in a 2,000-cue subtitle track across 60 undo steps)
/// retain only the mutated elements instead of 60 full array copies.
internal struct ArrayPatch<Element: Equatable & Sendable>: Equatable, Sendable {
    let startIndex: Int
    let oldElements: [Element]
    let newElements: [Element]

    static func diff(from old: [Element], to new: [Element]) -> ArrayPatch<Element>? {
        if RecordingProject.arraysShareStorage(old, new) {
            return nil
        }
        let oldCount = old.count
        let newCount = new.count
        return old.withUnsafeBufferPointer { oBuf in
            new.withUnsafeBufferPointer { nBuf in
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
                return ArrayPatch(
                    startIndex: prefix,
                    oldElements: Array(oBuf[prefix..<oldEnd]),
                    newElements: Array(nBuf[prefix..<newEnd])
                )
            }
        }
    }

    func applyForward(to array: inout [Element]) {
        if oldElements.count == 1 && newElements.count == 1 && startIndex >= 0 && startIndex < array.count {
            array[startIndex] = newElements[0]
            return
        }
        let clampedStart = min(max(0, startIndex), array.count)
        let endIndex = min(array.count, clampedStart + oldElements.count)
        array.replaceSubrange(clampedStart..<endIndex, with: newElements)
    }

    func applyBackward(to array: inout [Element]) {
        if oldElements.count == 1 && newElements.count == 1 && startIndex >= 0 && startIndex < array.count {
            array[startIndex] = oldElements[0]
            return
        }
        let clampedStart = min(max(0, startIndex), array.count)
        let endIndex = min(array.count, clampedStart + newElements.count)
        array.replaceSubrange(clampedStart..<endIndex, with: oldElements)
    }

    var estimatedRetainedBytes: Int {
        MemoryLayout<Self>.size + (oldElements.count + newElements.count) * MemoryLayout<Element>.stride
    }
}

// MARK: - ProjectUndoStack

/// Bounded value-type Copy-on-Write snapshot undo/redo stack for `RecordingProject`.
///
/// `RecordingProject` is composed exclusively of value types and CoW arrays, so retaining
/// up to `capacity` snapshots shares unchanged array buffers automatically while keeping
/// undo/redo transitions lossless for every field (present and future). Large mutable arrays
/// (`subtitleCues`, `captions`) are compacted into minimal prefix/suffix `ArrayPatch`es so
/// 60 localized edits on multi-thousand-cue tracks retain only a few kilobytes.
///
/// Supports drag-gesture coalescing (`beginCoalescedEdit(_:)` / `commitCoalescedEdit(changed:)`
/// or `commitCoalescedEdit(current:)`) and out-of-band metadata rebasing (`rebaseHistory(_:)`).
public struct ProjectUndoStack: Sendable {
    /// Default maximum number of retained undo entries.
    public static let defaultCapacity: Int = 60

    private enum ArrayStorage<Element: Equatable & Sendable>: Sendable {
        /// Array lives verbatim on `entry.project` (at most one uncompacted tip snapshot).
        case inline
        /// Array on `entry.project` is cleared to `[]`; minimal diff to adjacent state is stored here.
        case patch(ArrayPatch<Element>?)
    }

    private struct HistoryEntry: Sendable {
        var project: RecordingProject
        var subtitleCues: ArrayStorage<SubtitleCue>
        var captions: ArrayStorage<CaptionCue>

        static func inline(_ project: RecordingProject) -> HistoryEntry {
            HistoryEntry(project: project, subtitleCues: .inline, captions: .inline)
        }

        static func compacted(
            storing base: RecordingProject,
            diffFrom old: RecordingProject,
            to new: RecordingProject
        ) -> HistoryEntry {
            let subPatch = ArrayPatch.diff(from: old.subtitleCues, to: new.subtitleCues)
            let capPatch = ArrayPatch.diff(from: old.captions, to: new.captions)
            var stripped = base
            stripped.subtitleCues = []
            stripped.captions = []
            return HistoryEntry(project: stripped, subtitleCues: .patch(subPatch), captions: .patch(capPatch))
        }

        var isInline: Bool {
            if case .inline = subtitleCues { return true }
            return false
        }

        func materializeBackward(from current: RecordingProject) -> RecordingProject {
            var restored = project
            if case .patch(let patch) = subtitleCues {
                var arr = current.subtitleCues
                patch?.applyBackward(to: &arr)
                restored.subtitleCues = arr
            }
            if case .patch(let patch) = captions {
                var arr = current.captions
                patch?.applyBackward(to: &arr)
                restored.captions = arr
            }
            return restored
        }

        func materializeForward(from base: RecordingProject) -> RecordingProject {
            var restored = project
            if case .patch(let patch) = subtitleCues {
                var arr = base.subtitleCues
                patch?.applyForward(to: &arr)
                restored.subtitleCues = arr
            }
            if case .patch(let patch) = captions {
                var arr = base.captions
                patch?.applyForward(to: &arr)
                restored.captions = arr
            }
            return restored
        }

        var estimatedSubtitleAndCaptionBytes: Int {
            var bytes = 0
            switch subtitleCues {
            case .inline: bytes += project.subtitleCues.count * MemoryLayout<SubtitleCue>.stride
            case .patch(let p): bytes += p?.estimatedRetainedBytes ?? 0
            }
            switch captions {
            case .inline: bytes += project.captions.count * MemoryLayout<CaptionCue>.stride
            case .patch(let p): bytes += p?.estimatedRetainedBytes ?? 0
            }
            return bytes
        }
    }

    /// Maximum number of retained undo entries.
    public let capacity: Int

    /// Pre-edit entries, oldest first.
    private var undoEntries: [HistoryEntry] = []
    /// Post-edit entries available for redo, next-to-redo last.
    private var redoEntries: [HistoryEntry] = []
    /// Baseline captured at the start of an active coalesced edit transaction.
    private var coalescingBaseline: RecordingProject?

    /// Creates an empty undo stack with the given entry capacity (defaults to 60).
    public init(capacity: Int = ProjectUndoStack.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// Whether an undo step is available.
    public var canUndo: Bool {
        !undoEntries.isEmpty || coalescingBaseline != nil
    }

    /// Whether a redo step is available.
    public var canRedo: Bool {
        !redoEntries.isEmpty
    }

    /// Whether a coalesced edit transaction (e.g. an active drag gesture) is currently open.
    public var isCoalescing: Bool {
        coalescingBaseline != nil
    }

    /// Total number of recorded undo entries.
    public var undoCount: Int {
        undoEntries.count
    }

    /// Number of redo entries currently retained.
    public var redoCount: Int {
        redoEntries.count
    }

    /// Approximate bytes retained for `subtitleCues` and `captions` across all undo and redo entries.
    internal var estimatedRetainedLargeArrayBytes: Int {
        undoEntries.reduce(0) { $0 + $1.estimatedSubtitleAndCaptionBytes }
            + redoEntries.reduce(0) { $0 + $1.estimatedSubtitleAndCaptionBytes }
    }

    /// Applies an out-of-band metadata or media-binding update (such as Save As bundle rebinding
    /// or async orientation dimension correction) to every retained undo/redo entry and any active
    /// coalesced baseline so subsequent undo/redo restores preserve those bindings.
    public mutating func rebaseHistory(_ transform: (inout RecordingProject) -> Void) {
        for idx in undoEntries.indices {
            transform(&undoEntries[idx].project)
        }
        for idx in redoEntries.indices {
            transform(&redoEntries[idx].project)
        }
        if var baseline = coalescingBaseline {
            transform(&baseline)
            coalescingBaseline = baseline
        }
    }

    /// Records the state *before* a discrete edit mutates the project.
    /// Compacts any prior uncompacted tip snapshot against `previousProject` so at most one
    /// uncompacted entry exists. Ignored while a coalesced edit transaction is active.
    public mutating func recordBeforeMutation(_ previousProject: RecordingProject) {
        guard !isCoalescing else { return }
        if compactInlineTip(against: previousProject) == .duplicate {
            redoEntries.removeAll()
            return
        }
        appendUndoEntry(.inline(previousProject))
        redoEntries.removeAll()
    }

    /// Records a completed edit (`previousProject -> currentProject`), suppressing no-op edits
    /// where no fields changed and compacting large arrays immediately. Ignored while coalescing.
    public mutating func recordEdit(
        from previousProject: RecordingProject,
        to currentProject: RecordingProject
    ) {
        guard !isCoalescing, !RecordingProject.isIdentical(previousProject, currentProject) else {
            return
        }
        if compactInlineTip(against: previousProject) == .duplicate {
            undoEntries.removeLast()
        }
        appendUndoEntry(.compacted(storing: previousProject, diffFrom: previousProject, to: currentProject))
        redoEntries.removeAll()
    }

    /// Begins a coalesced edit transaction capturing an explicit pre-edit `baseline` snapshot.
    /// Subsequent `recordBeforeMutation` / `recordEdit` calls are ignored until `commitCoalescedEdit`.
    public mutating func beginCoalescedEdit(_ baseline: RecordingProject) {
        guard !isCoalescing else { return }
        if compactInlineTip(against: baseline) == .duplicate {
            undoEntries.removeLast()
        }
        coalescingBaseline = baseline
    }

    /// Finalizes an active coalesced edit started with `beginCoalescedEdit(_:)`.
    /// When `changed` is `true`, pushes the captured baseline as a single undo step and clears redo history.
    /// When `changed` is `false`, discards the coalesced edit without pushing an undo entry.
    public mutating func commitCoalescedEdit(changed: Bool = true) {
        guard let baseline = coalescingBaseline else { return }
        coalescingBaseline = nil
        if changed {
            if compactInlineTip(against: baseline) != .duplicate {
                appendUndoEntry(.inline(baseline))
            }
            redoEntries.removeAll()
        }
    }

    /// Finalizes an active coalesced edit by comparing the captured baseline against `currentProject`
    /// and compacting large arrays immediately. Preserves redo history when no fields changed.
    /// - Returns: `true` if a change was recorded onto the undo stack, `false` otherwise.
    @discardableResult
    public mutating func commitCoalescedEdit(current currentProject: RecordingProject) -> Bool {
        guard let baseline = coalescingBaseline else { return false }
        coalescingBaseline = nil
        guard !RecordingProject.isIdentical(baseline, currentProject) else { return false }
        if compactInlineTip(against: baseline) == .duplicate {
            undoEntries.removeLast()
        }
        appendUndoEntry(.compacted(storing: baseline, diffFrom: baseline, to: currentProject))
        redoEntries.removeAll()
        return true
    }

    /// Aborts an active coalesced edit and returns the pre-edit baseline snapshot without
    /// modifying the undo or redo stacks.
    @discardableResult
    public mutating func cancelCoalescedEdit() -> RecordingProject? {
        guard let baseline = coalescingBaseline else { return nil }
        coalescingBaseline = nil
        return baseline
    }

    /// Steps backward one edit using an externally managed `current` project state,
    /// pushing a compacted entry onto the redo stack and returning the restored project.
    @discardableResult
    public mutating func undo(current currentProject: RecordingProject) -> RecordingProject? {
        undo(current: currentProject, reconciling: { _ in })
    }

    /// Steps backward one edit, invoking `reconcile` on the restored project *before* comparing
    /// against `currentProject` so out-of-band state adjustments (such as asynchronously loaded
    /// `audioTracks`) are preserved seamlessly across undo/redo cycles.
    @discardableResult
    public mutating func undo(
        current currentProject: RecordingProject,
        reconciling reconcile: (inout RecordingProject) -> Void
    ) -> RecordingProject? {
        if let baseline = coalescingBaseline {
            coalescingBaseline = nil
            var restored = baseline
            reconcile(&restored)
            if !RecordingProject.isIdentical(restored, currentProject) {
                redoEntries = [.compacted(storing: currentProject, diffFrom: restored, to: currentProject)]
                return restored
            }
        }

        while let entry = undoEntries.popLast() {
            var restored = entry.materializeBackward(from: currentProject)
            reconcile(&restored)
            if !RecordingProject.isIdentical(restored, currentProject) {
                redoEntries.append(.compacted(storing: currentProject, diffFrom: restored, to: currentProject))
                return restored
            }
        }
        return nil
    }

    /// Steps forward one edit using an externally managed `current` project state,
    /// pushing a compacted entry onto the undo stack and returning the restored project.
    @discardableResult
    public mutating func redo(current currentProject: RecordingProject) -> RecordingProject? {
        redo(current: currentProject, reconciling: { _ in })
    }

    /// Steps forward one edit, invoking `reconcile` on the restored project *before* returning.
    /// If a coalesced drag is active when redo is triggered, the partial drag is discarded and
    /// its baseline is recorded on the undo stack instead of leaking intermediate drag state.
    @discardableResult
    public mutating func redo(
        current currentProject: RecordingProject,
        reconciling reconcile: (inout RecordingProject) -> Void
    ) -> RecordingProject? {
        guard let entry = redoEntries.popLast() else { return nil }
        let baseProject = cancelCoalescedEdit() ?? currentProject
        var restored = entry.materializeForward(from: baseProject)
        reconcile(&restored)
        if !RecordingProject.isIdentical(baseProject, restored) {
            if compactInlineTip(against: baseProject) == .duplicate {
                undoEntries.removeLast()
            }
            appendUndoEntry(.compacted(storing: baseProject, diffFrom: baseProject, to: restored))
        }
        return restored
    }

    // MARK: - Private Stack Management

    private enum TipCompactionResult {
        case none
        case compacted
        case duplicate
    }

    @discardableResult
    private mutating func compactInlineTip(against nextProject: RecordingProject) -> TipCompactionResult {
        guard let lastIndex = undoEntries.indices.last, undoEntries[lastIndex].isInline else {
            return .none
        }
        let tipProject = undoEntries[lastIndex].project
        if RecordingProject.isIdentical(tipProject, nextProject) {
            return .duplicate
        }
        undoEntries[lastIndex] = .compacted(storing: tipProject, diffFrom: tipProject, to: nextProject)
        return .compacted
    }

    private mutating func appendUndoEntry(_ entry: HistoryEntry) {
        undoEntries.append(entry)
        if undoEntries.count > capacity {
            undoEntries.removeFirst(undoEntries.count - capacity)
        }
    }
}
