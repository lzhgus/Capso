import CryptoKit
import EditorKit
import SwiftUI

/// Keep a fingerprint and the source intervals accepted by the user.
/// Cutting away part of an accepted interval need not trigger a new prompt.
struct BlurExportWarning: Identifiable {
    let id = UUID()
    let segmentID: UUID
    let time: Double
    let duration: Double
    let count: Int
    private struct Acceptance: Codable {
        let digest: Data
        let ranges: [Range<Double>]

        func covers(_ other: Acceptance) -> Bool {
            guard digest == other.digest else { return false }
            var i = 0
            for range in other.ranges {
                while i < ranges.count && ranges[i].upperBound <= range.lowerBound { i += 1 }
                guard i < ranges.count, ranges[i].lowerBound <= range.lowerBound,
                      ranges[i].upperBound >= range.upperBound else { return false }
            }
            return true
        }
    }
    private let pending: [UUID: Data]

    private static func key(_ id: UUID) -> String { "acceptedBlurWarning." + id.uuidString }

    static func invalidate(_ id: UUID, defaults: UserDefaults = .standard) {
        let key = key(id)
        if defaults.data(forKey: key) != nil { defaults.removeObject(forKey: key) }
    }

    init?(_ project: RecordingProject, defaults: UserDefaults = .standard) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var pending: [UUID: Data] = [:]
        var ranges: [(UUID, Range<Double>)] = []
        let kept = TrimRegion.keptRanges(duration: project.videoDuration, removing: project.trimRegions)
        for segment in project.effectSegments where segment.blurTrack != nil {
            let missing = segment.blurRuns.filter { $0.state == .unknown }.flatMap { run in
                kept.compactMap { piece -> Range<Double>? in
                    let a = max(piece.start, run.range.lowerBound)
                    let b = min(piece.end, run.range.upperBound)
                    return a < b ? a..<b : nil
                }
            }
            guard !missing.isEmpty else { continue }
            if let bytes = try? encoder.encode(segment) {
                let current = Acceptance(digest: Data(SHA256.hash(data: bytes)), ranges: missing)
                if let data = defaults.data(forKey: Self.key(segment.id)),
                   let accepted = try? JSONDecoder().decode(Acceptance.self, from: data),
                   accepted.covers(current) { continue }
                pending[segment.id] = try? encoder.encode(current)
            }
            ranges += missing.map { (segment.id, $0) }
        }
        guard let first = ranges.min(by: { $0.1.lowerBound < $1.1.lowerBound }) else { return nil }
        segmentID = first.0
        time = first.1.lowerBound
        duration = ranges.reduce(0) { $0 + $1.1.upperBound - $1.1.lowerBound }
        count = ranges.count
        self.pending = pending
    }

    func accept(defaults: UserDefaults = .standard) {
        for (id, data) in pending { defaults.set(data, forKey: Self.key(id)) }
    }
}

/// A nil warning means we are waiting for the analyzed project. Dismissing
/// the popover drops this action without cancelling the analysis itself.
struct BlurExportPrompt {
    enum Destination { case save, copy }
    let destination: Destination
    let warning: BlurExportWarning?
    let perform: @MainActor (EditorCoordinator) -> Void
}

extension EditorCoordinator {
    func requestExport(_ destination: BlurExportPrompt.Destination,
                       perform: @escaping @MainActor (EditorCoordinator) -> Void) {
        guard !isExporting else { return }
        let waiting = blurFollow.progress != nil
        let warning = waiting ? nil : BlurExportWarning(project)
        if waiting || warning != nil {
            blurFollow.exportPrompt = .init(destination: destination, warning: warning, perform: perform)
        } else {
            perform(self)
        }
    }
}

struct BlurWarningPopover: View {
    let warning: BlurExportWarning
    let review: () -> Void
    let proceed: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("A blur lost track of its content").fontWeight(.semibold)
            }
            if warning.count > 1 {
                Text("Not found: \(warning.count)").font(.caption).foregroundStyle(.secondary)
            }
            Text("For \(warning.duration.formatted(.number.precision(.fractionLength(1)))) s Capso couldn't find the content. The whole strip is blurred there, but anything that moved out of the strip is not covered. Check before you export.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Export Anyway") {
                    warning.accept()
                    proceed()
                }
                Button("Review", action: review).buttonStyle(.borderedProminent)
            }
            Text("Asked once for this blur.")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(16).frame(width: 330)
    }
}
