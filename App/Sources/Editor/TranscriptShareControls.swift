import SwiftUI

struct TranscriptShareControls: View {
    let state: TranscriptPage.State
    let enabled: Bool
    @Binding var sharing: Bool
    let retry: () -> Void

    var body: some View {
        if state != .hidden {
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                if enabled {
                    Text("Share Page")
                        .textCase(.uppercase)
                        .font(.system(size: 10, weight: .medium))
                        .tracking(0.7)
                        .foregroundStyle(.secondary)
                    Toggle(isOn: $sharing) {
                        Text("Show Transcript")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch)
                    .font(.system(size: 13))
                    .disabled(state == .noTranscript)
                    if state != .noTranscript {
                        Text("Adds this text and the chapters to the share page, and updates them whenever you save changes. Words you cut or muted are never uploaded.")
                            .foregroundStyle(.secondary)
                    }
                }
                status
            }
            .font(.system(size: 11))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlSize(.small)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .hidden, .off:
            EmptyView()
        case .noTranscript:
            Text("Transcribe this recording first.")
        case .nextUpload:
            Text("Will be added the next time you upload this recording.")
        case .updated(let date):
            TimelineView(.periodic(from: .now, by: 60)) { _ in
                let relative = date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
                Text("On the share page · Updated \(relative)")
            }
        case .updating:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Updating…")
            }
        case .lookupFailed:
            failure("Couldn't check the share page.")
        case .limit(let reason):
            switch reason {
            case .chapterCount:
                Text("Too many chapters to share. Remove some chapters and save again.")
            case .lineCount:
                Text("Too many sentences to share. Shorten the transcript and save again.")
            case .fileSize:
                Text("The transcript is too large to share. Shorten it and save again.")
            case .lineLength:
                Text("One word is too long to share. Shorten it and save again.")
            case .titleLength:
                Text("A chapter title is too long to share. Shorten it and save again.")
            }
        case .failed:
            failure("Couldn't update. The share page still shows the earlier version.")
        case .initialFailure:
            failure("Couldn't add the transcript to the share page.")
        case .offline:
            Text("Offline. The share page will update when you're back online.")
        case .changed:
            Text("The share page shows the version you uploaded. Upload again to update it.")
        case .mutedTrack:
            Text("Not shared: a sound track this transcript was made from is muted. Unmute it or transcribe again.")
        case .soundOff:
            Text("Not shared: the sound is off.")
        case .published:
            Text("Transcript is on the share page.")
        case .removeOnly:
            HStack {
                Text("Transcript is on the share page.")
                Spacer(minLength: 4)
                Button("Remove") { sharing = false }
            }
        case .removalFailed:
            failure("Couldn't remove it yet. The transcript is still on the share page.")
        }
    }

    private func failure(_ message: LocalizedStringKey) -> some View {
        HStack {
            Label {
                Text(message)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(.orange)
            Spacer(minLength: 4)
            Button("Retry", action: retry)
        }
    }
}
