import AVKit
import CaptureKit
import SwiftUI

struct SubtitleCaptureView: View {
    @Bindable var controller: SubtitleCaptureController
    private var session: SubtitleSession { controller.session }
    private var idle: Bool { controller.activity == .idle }
    private var scanning: Bool { controller.activity == .scanning }
    private var stack: SubtitleStack { session.stack }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sourcePane
                    .frame(maxWidth: .infinity)
                Divider()
                SubtitlePreview(session: session, editable: idle && !controller.isConfirmingDiscard)
                    .frame(minWidth: 264, idealWidth: 320, maxWidth: 340)
                    .background(.quaternary.opacity(0.35))
            }
            Divider()
            if controller.isConfirmingDiscard {
                discardConfirmationBar
            } else {
                footer
            }
        }
    }

    private var discardConfirmationBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("Discard this subtitle capture?")
                .font(.callout.weight(.medium))
            Spacer()
            Button("Keep Editing", action: controller.keepEditing)
                .keyboardShortcut(.cancelAction)
            Button("Discard", role: .destructive, action: controller.confirmDiscard)
                .buttonStyle(.borderedProminent)
                .tint(.red)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.bar)
    }

    private var sourcePane: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Video", systemImage: "film")
                    .font(.headline)
                Spacer()
                Button(action: controller.replaceFirstFrame) {
                    Label("Set First Frame", systemImage: "photo.badge.plus")
                }
                .disabled(!idle || !stack.strips.isEmpty || controller.isConfirmingDiscard)
                .help("Set the first frame before adding any subtitles.")
            }

            ZStack {
                Color.black
                Image(decorative: session.currentFrame, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay {
                        if let player = controller.player, controller.isPlaying {
                            SubtitlePlayerView(player: player)
                                .onReceive(NotificationCenter.default.publisher(
                                    for: .AVPlayerItemDidPlayToEndTime, object: player.currentItem
                                )) { _ in
                                    controller.pausePlayback(at: session.source.duration ?? 0)
                                }
                        }
                    }
                    .overlay {
                        SubtitleBandOverlayHost(session: session, editable: idle && !controller.isConfirmingDiscard)
                    }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if let duration = session.source.duration {
                SubtitlePlaybackControls(controller: controller, duration: duration)
                    .disabled(!idle || controller.isConfirmingDiscard)
            }
            HStack {
                Text("Drag to select the subtitle strip. Drag its edges to resize.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") { session.band = SubtitleBand(frameHeight: session.currentFrame.height) }
                    .buttonStyle(.link)
                    .disabled(!idle || controller.isConfirmingDiscard)
            }
            .font(.callout)

            Divider()
            HStack(spacing: 12) {
                Picker("Capture Mode", selection: $controller.mode) {
                    Text("Manual").tag(SubtitleCaptureController.Mode.manual)
                    Text("Automatic").tag(SubtitleCaptureController.Mode.automatic)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 210, alignment: .leading)
                .labelsHidden()
                .disabled((!idle && !scanning) || controller.isConfirmingDiscard)
                Spacer()
                captureButton
            }
            .controlSize(.large)

            Text(status)
                .font(.callout)
                .foregroundStyle(controller.message == nil ? Color.secondary : Color.red)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .topLeading)
                .lineLimit(2)
                .help(status)
        }
        .padding(20)
    }

    private var status: String {
        if let message = controller.message { return message }
        if controller.mode == .manual {
            return String(localized: "The first frame is included. Append a strip when the next subtitle appears.")
        }
        if controller.isAtEnd {
            return stack.strips.isEmpty
                ? String(localized: "No new subtitles found. Check the strip and seek back to try again.")
                : String(localized: "Scan complete. Review the image before saving.")
        }
        return String(localized: "Scan visible subtitles from the current position to the end of the video.")
    }

    private var captureButton: some View {
        Button(action: controller.capture) {
            if controller.mode == .manual {
                Label("Append Subtitle", systemImage: "plus")
            } else if scanning {
                Label("Pause", systemImage: "pause.fill")
            } else {
                Label("Start Scan", systemImage: "play.fill")
            }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.return, modifiers: [])
        .disabled(!controller.canCapture)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Cancel", action: controller.requestCancel)
                .keyboardShortcut(.cancelAction)
                .disabled(controller.activity == .exporting || controller.activity == .choosingFile)
            Text(verbatim: "\(stack.firstFrame.width) × \(stack.height) px")
                .monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            if !idle { ProgressView().controlSize(.small) }
            Group {
                Button("Annotate", systemImage: "pencil.tip.crop.circle") { controller.finish(.annotate) }
                Button { controller.finish(.copy) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .keyboardShortcut("c", modifiers: .command)
                Button("Save PNG…", systemImage: "square.and.arrow.down") { controller.savePNG() }
                    .keyboardShortcut("s", modifiers: .command)
                Button("Done", systemImage: "checkmark") { controller.finish(.done) }
                    .help("Use your usual screenshot actions.")
            }
            .disabled(!idle)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

/// Isolated leaf host for `SubtitleBandOverlay` so 60-120Hz strip drags do not
/// invalidate the surrounding video pane or preview strip list.
private struct SubtitleBandOverlayHost: View {
    @Bindable var session: SubtitleSession
    let editable: Bool

    var body: some View {
        SubtitleBandOverlay(band: $session.band)
            .allowsHitTesting(editable)
    }
}

struct SubtitleBandOverlay: View {
    @Binding var band: SubtitleBand
    var showsDragHint: Bool = false
    @State private var initialBand: SubtitleBand?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let scale = size.height / CGFloat(band.frameHeight)
            let top = CGFloat(band.rows.lowerBound) * scale
            let bottom = CGFloat(band.rows.upperBound) * scale
            let placeHintBelow = top < 44 && (size.height - bottom) >= 44
            ZStack(alignment: .top) {
                Color.black.opacity(0.38).frame(height: top)
                Color.black.opacity(0.38).frame(height: max(0, size.height - bottom)).offset(y: bottom)
                Rectangle().strokeBorder(.cyan, lineWidth: 2)
                    .frame(height: bottom - top).offset(y: top)
                ForEach(0..<2) { index in
                    let edge = index == 0 ? top : bottom
                    Capsule().fill(.white).frame(width: 38, height: 5)
                        .shadow(radius: 2).offset(y: max(0, min(edge - 2.5, size.height - 5)))
                }
                if showsDragHint, size.width >= 160 {
                    dragHintBadge(maxWidth: max(120, size.width - 20))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 10)
                        .offset(y: placeHintBelow
                            ? min(size.height - 32, bottom + 8)
                            : max(8, top - 34))
                        .allowsHitTesting(false)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                if initialBand == nil { initialBand = band }
                band = (initialBand ?? band).dragged(
                    from: value.startLocation.y, to: value.location.y, previewHeight: size.height
                )
            }.onEnded { _ in initialBand = nil })
        }
        .accessibilityElement()
        .accessibilityLabel("Subtitle Strip")
        .accessibilityValue(Text(verbatim: "\(band.rows.lowerBound) – \(band.rows.upperBound) px"))
    }

    private func dragHintBadge(maxWidth: CGFloat) -> some View {
        HStack(spacing: 6) {
            Text("Drag to select the subtitle strip. Drag its edges to resize.")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Rectangle()
                .fill(Color.white.opacity(0.22))
                .frame(width: 1, height: 11)
            Text(verbatim: "\(band.rows.count) px")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color(red: 0, green: 0.84, blue: 1))
                .fixedSize()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(maxWidth: min(maxWidth, 420), alignment: .leading)
        .background(Color(red: 0.08, green: 0.10, blue: 0.14).opacity(0.90), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color.cyan.opacity(0.55), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.32), radius: 6, y: 2)
    }
}

/// Two-step inline delete guard so an accidental tap on the subtitle strip
/// trash button never permanently discards a captured frame.
struct SubtitleStripDeleteConfirmation: Equatable {
    private(set) var pendingStripID: UUID?

    func isConfirming(_ stripID: UUID?) -> Bool {
        guard let stripID else { return false }
        return pendingStripID == stripID
    }

    mutating func requestDelete(id: UUID?) {
        pendingStripID = id
    }

    mutating func cancel() {
        pendingStripID = nil
    }

    /// Consumes and returns the strip ID only when confirmation matches `id`.
    mutating func confirmDelete(id: UUID?) -> UUID? {
        guard let id, pendingStripID == id else { return nil }
        pendingStripID = nil
        return id
    }

    mutating func sync(selection: UUID?, editable: Bool) {
        guard editable, let selection, pendingStripID == selection else {
            pendingStripID = nil
            return
        }
    }
}

struct SubtitlePreview: View {
    let session: SubtitleSession
    let editable: Bool
    var compact = false
    @State private var selection: UUID?
    @State private var deleteConfirmation = SubtitleStripDeleteConfirmation()

    private var strips: [SubtitleStack.Strip] { session.stack.strips }
    private var index: Int? { strips.firstIndex { $0.id == selection } }
    private var isConfirmingDelete: Bool { editable && deleteConfirmation.isConfirming(selection) }

    var body: some View {
        VStack(spacing: compact ? 6 : 14) {
            if !compact {
                HStack {
                    Label("Preview", systemImage: "photo.stack").font(.headline)
                    Spacer()
                    Text("\(strips.count)").monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: "captions.bubble").foregroundStyle(.secondary)
                }
                .frame(height: 22)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        Image(decorative: session.stack.firstFrame, scale: 1)
                            .resizable().aspectRatio(contentMode: .fit)
                            .accessibilityLabel("First Frame")
                        ForEach(strips) { strip in
                            Button { selection = strip.id } label: {
                                Image(decorative: strip.image, scale: 1)
                                    .resizable().aspectRatio(contentMode: .fit)
                                    .overlay {
                                        if selection == strip.id && editable {
                                            Rectangle().strokeBorder(Color.accentColor, lineWidth: 2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Subtitle Strip")
                            .id(strip.id)
                        }
                    }
                }
                .onAppear {
                    if compact, let last = strips.last { selection = last.id }
                }
                .onChange(of: strips.count) { previous, current in
                    if current > previous || index == nil { selection = strips.last?.id }
                    deleteConfirmation.sync(selection: selection, editable: editable)
                }
                .onChange(of: selection) { _, id in
                    deleteConfirmation.sync(selection: id, editable: editable)
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: editable) { _, isEditable in
                    deleteConfirmation.sync(selection: selection, editable: isEditable)
                }
                .onChange(of: index) { _, _ in
                    if let selection { proxy.scrollTo(selection) }
                }
            }

            if compact && strips.isEmpty {
                Label("First Frame", systemImage: "photo")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: compact ? 6 : 14) {
                    if isConfirmingDelete {
                        Button {
                            deleteConfirmation.cancel()
                        } label: {
                            if compact {
                                Image(systemName: "xmark")
                                    .accessibilityLabel("Cancel")
                            } else {
                                Text("Cancel")
                            }
                        }
                        .help("Cancel")
                        Spacer()
                        Button(role: .destructive) {
                            if let id = deleteConfirmation.confirmDelete(id: selection) {
                                session.stack.remove(id: id)
                            }
                        } label: {
                            if compact {
                                Label("Delete", systemImage: "trash")
                                    .font(.caption.weight(.semibold))
                            } else {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .help("Delete")
                    } else {
                        Button { move(-1) } label: { Image(systemName: "arrow.up") }
                            .disabled(index == nil || index == 0).help("Move Up")
                        Button { move(1) } label: { Image(systemName: "arrow.down") }
                            .disabled(index == nil || index == strips.count - 1).help("Move Down")
                        Spacer()
                        Button(role: .destructive) {
                            deleteConfirmation.requestDelete(id: selection)
                        } label: {
                            if compact { Image(systemName: "trash").accessibilityLabel("Delete") }
                            else { Label("Delete", systemImage: "trash") }
                        }
                        .help("Delete")
                        .disabled(selection == nil)
                    }
                }
                .padding(.top, compact ? 2 : 0)
                .padding(.bottom, compact ? 4 : 0)
                .disabled(!editable)
            }
        }
        .padding(compact ? 8 : 20)
    }

    private func move(_ offset: Int) {
        guard let selection else { return }
        session.stack.move(id: selection, by: offset)
    }
}

private struct SubtitlePlaybackControls: View {
    let controller: SubtitleCaptureController
    let duration: TimeInterval
    @State private var scrub: TimeInterval?

    private var time: TimeInterval { scrub ?? controller.playhead ?? controller.session.position }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: controller.togglePlayback) {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill").frame(width: 16)
            }
            .keyboardShortcut(.space, modifiers: [])
            Button { controller.stepFrame(by: -1) } label: { Image(systemName: "backward.frame.fill") }
                .keyboardShortcut(.leftArrow, modifiers: []).help("Previous Frame")
                .disabled(time <= 0)
            Button { controller.stepFrame(by: 1) } label: { Image(systemName: "forward.frame.fill") }
                .keyboardShortcut(.rightArrow, modifiers: []).help("Next Frame")
                .disabled(time >= duration)
            Slider(value: Binding(get: { time }, set: { scrub = $0 }), in: 0...duration) { editing in
                if !editing, let scrub {
                    controller.seek(to: scrub)
                    self.scrub = nil
                }
            }
            .accessibilityLabel("Video Position")
            Text(verbatim: "\(label(time)) / \(label(duration))")
                .font(.caption.monospacedDigit())
        }
        .buttonStyle(.plain)
    }

    private func label(_ value: TimeInterval) -> String {
        String(format: "%02d:%05.2f", Int(value) / 60, value.truncatingRemainder(dividingBy: 60))
    }
}

private struct SubtitlePlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
}
