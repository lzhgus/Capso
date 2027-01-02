import AccountKit
import EditorKit
import Foundation
import HistoryKit

extension HistoryCoordinator {
    /// Only history carries the association between a recording and its public
    /// link. A copied project bundle must never acquire the source's link.
    func transcriptPage(for manifest: URL, project: RecordingProject, access: CloudAccess = .shared) -> TranscriptPage {
        guard let id = UUID(uuidString: manifest.deletingLastPathComponent().lastPathComponent),
              storedManifestURL(for: id)?.standardizedFileURL == manifest.standardizedFileURL else {
            return access.transcripts.makePage()
        }
        let entry = recordingEntry(id)
        let link = entry?.cloudURL.flatMap(URL.init(string:))
        let page = transcriptPage(id, access: access, link: link)
        if let url = link, CloudDestination.isShareLink(url) {
            let version = entry?.cloudVersion ?? "unreadable"
            let matches = version != "raw" && version != "unreadable" && recordingExports.version(at: manifest) == version
            page.attach(url, raw: version == "raw", verified: matches ? project : nil)
        }
        return page
    }

    private func transcriptPage(_ id: UUID, access: CloudAccess, link: URL? = nil) -> TranscriptPage {
        if let existing = transcriptPages[id] { return existing }
        let page = access.transcripts.makePage(for: link)
        transcriptPages[id] = page
        return page
    }

    /// Publication runs after the video transfer committed, independently of
    /// clipboard delivery. Re-read consent in case it changed during rendering.
    func recordingPublished(_ id: UUID, link: URL, uploaded: RecordingProject?, access: CloudAccess,
                            owner: UUID?, file: UUID?) {
        guard CloudDestination.isShareLink(link), let manifest = storedManifestURL(for: id) else { return }
        let page = transcriptPage(id, access: access)
        page.attach(link, raw: uploaded == nil, verified: uploaded, owner: owner, file: file)
        guard page.enabled, let saved = savedRecording(at: manifest) else { return }
        page.saved(saved)
    }

    func recoverTranscript(_ result: UploadResult, access: CloudAccess) {
        guard let item = result.history, let version = item.version,
              let manifest = storedManifestURL(for: item.id), !result.cancellationRequested,
              [.originalRecording, .editedRecording, .recording].contains(result.kind),
              recordingExports.version(at: manifest) == version else { return }
        let project = version == "raw" ? nil : savedRecording(at: manifest)
        guard version == "raw" || project != nil else { return }
        recordingPublished(item.id, link: result.link, uploaded: project, access: access,
                           owner: access.openedAccount?.accountID, file: result.id)
    }

    private func savedRecording(at manifest: URL) -> RecordingProject? {
        guard let value = try? CapsoProjectBundle.loadManifest(from: manifest, rebindingVideoURL: manifest,
                                                                cursorTelemetryURL: nil),
              value.outputFormat == "mp4" else { return nil }
        return value.project
    }
}
