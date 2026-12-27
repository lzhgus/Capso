import ShareKit
import SwiftUI

@MainActor
@Observable
final class UploadActivity {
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
    // Only links produced here can race a later image revision. Never infer a
    // deletion target from arbitrary links imported into history.
    @ObservationIgnored private var images: [UUID: (version: Version, link: URL)] = [:]
    @ObservationIgnored var removeReplacedImage: ((UUID, URL) -> Void)?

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
        images[id] = nil
        for transfer in active[id] ?? [] { transfer.activity.cancel() }
    }

    func cancelAll() {
        images.removeAll()
        for id in active.keys { cancel(id) }
    }

    @MainActor
    struct Handle {
        private let registry: UploadRegistry
        private let id: UUID
        private var version: Version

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
        func start(_ perform: @escaping @MainActor (UploadActivity) async throws -> URL) -> UploadActivity {
            if let activity { return activity }
            // Saving a project never gets here. Only an explicit upload of
            // the replacement retires the original, even if rendering fails.
            registry.active[id]?.removeAll { earlier in
                guard version.replaces(earlier.version) else { return false }
                earlier.activity.cancel()
                return true
            }
            let activity = UploadActivity()
            registry.active[id, default: []].append(Transfer(version: version, activity: activity))
            activity.task = Task {
                defer {
                    registry.active[id]?.removeAll { $0.activity === activity }
                    if registry.active[id]?.isEmpty == true { registry.active[id] = nil }
                }
                do {
                    let link = try await perform(activity)
                    try Task.checkCancellation()
                    if let old = registry.images[id], version.replaces(old.version) {
                        registry.images[id] = nil
                        if old.link != link { registry.removeReplacedImage?(id, old.link) }
                    }
                    if case .stored = version {
                        registry.images[id] = (version, link)
                    }
                    return .success(link)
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

struct UploadProgressButton: View {
    let activity: UploadActivity
    let size: CGSize
    @State private var hovering = false

    var body: some View {
        let fraction = activity.progress?.fraction ?? 0
        Button { activity.cancel() } label: {
            UploadProgressFace(fraction: fraction, hovering: hovering)
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Cancel Upload")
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
