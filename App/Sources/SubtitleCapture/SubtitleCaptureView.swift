import AVKit
import CaptureKit
import KeyboardShortcuts
import SwiftUI

struct SubtitleCaptureView: View {
    @Bindable var controller: SubtitleCaptureWindow
    private var session: SubtitleSession { controller.session }
    private var idle: Bool { controller.activity == .idle }
    private var scanning: Bool { controller.activity == .scanning }
    private var stack: SubtitleStack { session.stack }

    var body: some View {
        if controller.isCompact {
            HStack(spacing: 12) {
                stripCount
                Spacer()
                captureButton
                compactButton
            }
            .padding(.horizontal, 12)
            .frame(maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    sourcePane
                        .frame(maxWidth: .infinity)
                    Divider()
                    SubtitlePreview(session: session, editable: idle)
                        .frame(minWidth: 264, idealWidth: 320, maxWidth: 340)
                        .background(.quaternary.opacity(0.35))
                }
                Divider()
                footer
            }
        }
    }

    private var sourcePane: some View {
        @Bindable var session = session
        return VStack(spacing: 14) {
            HStack {
                Label(
                    controller.isLive ? String(localized: "Screen Area") : String(localized: "Video"),
                    systemImage: controller.isLive ? "display" : "film"
                )
                .font(.headline)
                Spacer()
                Button(action: controller.replaceFirstFrame) {
                    Label(
                        controller.isLive ? String(localized: "Retake First Frame") : String(localized: "Set First Frame"),
                        systemImage: "photo.badge.plus"
                    )
                }
                .disabled(!idle || !stack.strips.isEmpty)
                .help("Set the first frame before adding any subtitles.")
                if controller.isLive { compactButton }
            }

            ZStack {
                Color.black
                Image(decorative: session.currentFrame, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay {
                        if let player = controller.player, controller.playhead != nil {
                            SubtitlePlayerView(player: player)
                                .onReceive(NotificationCenter.default.publisher(
                                    for: .AVPlayerItemDidPlayToEndTime, object: player.currentItem
                                )) { _ in
                                    controller.pausePlayback(at: session.source.duration ?? 0)
                                }
                        }
                    }
                    .overlay {
                        SubtitleBandOverlay(band: $session.band)
                            .allowsHitTesting(idle)
                    }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if let duration = session.source.duration {
                SubtitlePlaybackControls(controller: controller, duration: duration)
                    .disabled(!idle)
            }
            HStack {
                Text("Drag to select the subtitle strip. Drag its edges to resize.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") { session.band = SubtitleBand(frameHeight: session.currentFrame.height) }
                    .buttonStyle(.link)
                    .disabled(!idle)
            }
            .font(.callout)

            Divider()
            HStack(spacing: 12) {
                Picker("Capture Mode", selection: $controller.mode) {
                    Text("Manual").tag(SubtitleCaptureWindow.Mode.manual)
                    Text("Automatic").tag(SubtitleCaptureWindow.Mode.automatic)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 210, alignment: .leading)
                .labelsHidden()
                .disabled(!idle && !scanning)
                Spacer()
                if controller.mode == .manual && controller.isLive,
                   let shortcut = KeyboardShortcuts.getShortcut(for: .appendSubtitle) {
                    Text(shortcut.description).foregroundStyle(.secondary)
                }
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
        if controller.isLive {
            return String(localized: "Play the video in the selected area. New subtitles are detected on this Mac.")
        }
        return String(localized: "Scan visible subtitles from the current position to the end of the video.")
    }

    private var stripCount: some View {
        HStack(spacing: 5) {
            if controller.message != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).help(controller.message ?? "")
            } else {
                Image(systemName: "captions.bubble")
            }
            Text("\(stack.strips.count)").monospacedDigit()
        }
    }

    private var compactButton: some View {
        Button(action: controller.toggleCompact) {
            Image(systemName: controller.isCompact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
        }
        .help(controller.isCompact ? String(localized: "Show Editor") : String(localized: "Compact Controls"))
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
            Button("Cancel", action: controller.cancel)
                .keyboardShortcut(.cancelAction)
                .disabled(controller.activity == .exporting || controller.activity == .choosingFile)
            Text(verbatim: "\(stack.firstFrame.width) × \(stack.height) px")
                .monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            if !idle { ProgressView().controlSize(.small) }
            Group {
                Button { controller.finish(.copy) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .keyboardShortcut("c", modifiers: .command)
                Button("Save PNG…", action: controller.savePNG)
                    .keyboardShortcut("s", modifiers: .command)
                Button("Done") { controller.finish(.done) }
                    .help("Use your usual screenshot actions.")
            }
            .disabled(!idle)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

private struct SubtitleBandOverlay: View {
    @Binding var band: SubtitleBand
    @State private var initialBand: SubtitleBand?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let scale = size.height / CGFloat(band.frameHeight)
            let top = CGFloat(band.rows.lowerBound) * scale
            let bottom = CGFloat(band.rows.upperBound) * scale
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
}

private struct SubtitlePreview: View {
    let session: SubtitleSession
    let editable: Bool
    @State private var selection: UUID?

    private var strips: [SubtitleStack.Strip] { session.stack.strips }
    private var index: Int? { strips.firstIndex { $0.id == selection } }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Preview", systemImage: "photo.stack").font(.headline)
                Spacer()
                Text("\(strips.count)").monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "captions.bubble").foregroundStyle(.secondary)
            }
            .frame(height: 22)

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
                .onChange(of: strips.count) { previous, current in
                    if current > previous || index == nil { selection = strips.last?.id }
                }
                .onChange(of: selection) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: index) { _, _ in
                    if let selection { proxy.scrollTo(selection) }
                }
            }

            HStack(spacing: 14) {
                Button { move(-1) } label: { Image(systemName: "arrow.up") }
                    .disabled(index == nil || index == 0).help("Move Up")
                Button { move(1) } label: { Image(systemName: "arrow.down") }
                    .disabled(index == nil || index == strips.count - 1).help("Move Down")
                Spacer()
                Button(role: .destructive) {
                    if let selection { session.stack.remove(id: selection) }
                } label: { Label("Delete", systemImage: "trash") }
                .disabled(selection == nil)
            }
            .disabled(!editable)
        }
        .padding(20)
    }

    private func move(_ offset: Int) {
        guard let selection else { return }
        session.stack.move(id: selection, by: offset)
    }
}

private struct SubtitlePlaybackControls: View {
    let controller: SubtitleCaptureWindow
    let duration: TimeInterval
    @State private var scrub: TimeInterval?

    private var time: TimeInterval { scrub ?? controller.playhead ?? controller.session.position }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: controller.togglePlayback) {
                Image(systemName: controller.playhead == nil ? "play.fill" : "pause.fill").frame(width: 16)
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
