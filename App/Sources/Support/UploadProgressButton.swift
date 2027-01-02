import AccountKit
import ShareKit
import SwiftUI

@MainActor
@Observable
final class UploadActivity {
    @TaskLocal static var current: UploadActivity?
    var history: UploadHistory?
    var cloudFile: (owner: UUID, id: UUID)?
    var editedImage: Bool?
    var automatic = false
    // Automatic uploads without a screenshot card share a single replaceable notice.
    var backgroundNotices: CloudUploadNotices?
    var publishedAfterCancel = false
    var cloudProblem: CloudUploadProblem?
    var waitingCount = 0
    var waiting: Bool { waitingCount > 0 }
    var dismissedWait = false

    private(set) var progress: UploadProgress?
    @ObservationIgnored fileprivate(set) var task: Task<Result<URL, Error>, Never>?

    func report(_ value: UploadProgress) {
        // The small ring and its accessibility value resolve to whole percentages.
        if let progress, value.sent < value.total,
           (progress.fraction * 100).rounded() == (value.fraction * 100).rounded() { return }
        progress = value
    }

    func cancel() { task?.cancel() }

    func value() async throws -> URL {
        guard let task else { throw CancellationError() }
        return try await task.value.get()
    }
}

/// Register before any preparation can suspend. Views observe the same task
/// even when they appear after the transfer has started.
@MainActor @Observable
final class UploadRegistry {
    private enum Version: Equatable {
        case stored(Int)
        case draft(UUID, source: Int)
        case recording(String)

        func replaces(_ earlier: Version) -> Bool {
            switch (self, earlier) {
            case (.stored(let next), .stored(let previous)): next > previous
            case (.draft(_, let source), .stored(let original)): original <= source
            case (.recording(let next), .recording("raw")): next != "raw"
            default: false
            }
        }
    }
    private struct Transfer {
        let version: Version
        let activity: UploadActivity
    }

    private var active: [UUID: [Transfer]] = [:]

    func draftActivity(_ id: UUID) -> UploadActivity? {
        active[id]?.first {
            if case .draft = $0.version { return true }
            return false
        }?.activity
    }

    subscript(id: UUID) -> UploadActivity? {
        active[id]?.first?.activity
    }

    func cancel(_ id: UUID) {
        for transfer in active[id] ?? [] { transfer.activity.cancel() }
    }

    func cancelAll() {
        for id in active.keys { cancel(id) }
    }

    @MainActor
    struct Handle {
        private let registry: UploadRegistry
        private let id: UUID
        private var version: Version
        var editedImage = false

        init(_ registry: UploadRegistry = UploadRegistry(), id: UUID = UUID(), revision: Int = 0) {
            self.registry = registry
            self.id = id
            version = .stored(revision)
        }

        init(_ registry: UploadRegistry, id: UUID, recordingVersion: String) {
            self.registry = registry
            self.id = id
            version = .recording(recordingVersion)
        }

        var activity: UploadActivity? {
            registry.active[id]?.first { $0.version == version }?.activity
        }

        func draft() -> Handle {
            var copy = self
            guard case .stored(let revision) = version else { return self }
            copy.version = .draft(UUID(), source: revision)
            return copy
        }

        @discardableResult
        func start(automatic: Bool = false, _ perform: @escaping @MainActor (UploadActivity) async throws -> URL) -> UploadActivity {
            if let activity { return activity }
            // Saving a project never gets here. Only an explicit upload of
            // the replacement retires the original, even if rendering fails.
            registry.active[id]?.removeAll { earlier in
                guard version.replaces(earlier.version) else { return false }
                earlier.activity.cancel()
                return true
            }
            let activity = UploadActivity()
            activity.automatic = automatic
            switch version {
            case .recording(let value): activity.history = .init(id: id, version: value)
            case .stored:
                activity.history = .init(id: id)
                activity.editedImage = editedImage
            case .draft:
                activity.editedImage = true // No saved history version yet.
            }
            registry.active[id, default: []].append(Transfer(version: version, activity: activity))
            activity.task = Task {
                defer {
                    registry.active[id]?.removeAll { $0.activity === activity }
                    if registry.active[id]?.isEmpty == true { registry.active[id] = nil }
                }
                do {
                    // Once the destination has committed, cancellation cannot undo success.
                    return .success(try await UploadActivity.$current.withValue(activity) {
                        try await perform(activity)
                    })
                } catch {
                    return .failure(error)
                }
            }
            return activity
        }
    }
}

/// An editor can change while its previous export is in flight.
@MainActor
final class EditorUploads {
    let source: UploadRegistry.Handle
    let draft: UploadRegistry.Handle
    private(set) var selected: UploadRegistry.Handle

    init(source: UploadRegistry.Handle = .init()) {
        self.source = source
        draft = source.draft()
        selected = draft
    }

    func handle(edited: Bool) -> UploadRegistry.Handle { edited ? draft : source }

    func select(edited: Bool) {
        selected = handle(edited: edited)
    }
}

// Upload and cancel share a hit target. Ignore the second click in either
// direction, then allow cancellation without starting another upload.
@MainActor
func handleUploadClick(cancelling: Bool = false, _ action: () -> Void) {
    if let event = NSApp.currentEvent,
       event.type == .leftMouseDown || event.type == .leftMouseUp,
       cancelling ? event.clickCount == 2 : event.clickCount > 1 { return }
    action()
}

struct UploadProgressButton: View {
    let activity: UploadActivity
    let size: CGSize
    @State private var hovering = false

    var body: some View {
        let fraction = activity.progress?.fraction ?? 0
        Button { handleUploadClick(cancelling: true, activity.cancel) } label: {
            UploadProgressFace(fraction: fraction, hovering: hovering)
                .foregroundStyle(activity.waiting ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.foreground))
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(activity.waiting ? Text("Waiting for network. The upload will continue.") : Text("Cancel Upload"))
        .accessibilityLabel("Cancel Upload")
        .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
    }
}

struct UploadProgressFace: View {
    let fraction: Double
    let hovering: Bool

    var body: some View {
        ZStack {
            if hovering {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .medium))
            } else {
                Circle().stroke(lineWidth: 2).opacity(0.3)
                Circle().trim(from: 0, to: fraction).stroke(lineWidth: 2)
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: 16, height: 16)
    }
}
