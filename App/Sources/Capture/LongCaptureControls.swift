import CaptureKit
import KeyboardShortcuts
import SwiftUI

struct LongCaptureControls: View {
    let model: LongCaptureModel
    let availableWidth: CGFloat
    var onSizeChange: (CGSize) -> Void

    private var compact: Bool { availableWidth < 840 }
    private var narrow: Bool { availableWidth < 560 }
    private var subtitles: SubtitleCaptureWindow? { model.subtitles }

    var body: some View {
        VStack(spacing: 7) {
            if model.phase == .confirmingDiscard {
                Text("Discard this subtitle capture?")
                    .font(.callout.weight(.medium))
                    .frame(maxWidth: availableWidth - 20)
                    .fixedSize(horizontal: false, vertical: true)
                let layout = availableWidth < 420 ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    action("Keep Editing", icon: "arrow.uturn.backward", perform: model.cancel)
                    action("Discard", icon: "trash", color: .red, perform: model.discard)
                }
            } else {
                if let error = subtitles?.message {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                        .frame(maxWidth: min(availableWidth - 24, 400))
                        .fixedSize(horizontal: false, vertical: true)
                } else if model.editingBand {
                    Text("Drag to select the subtitle strip. Drag its edges to resize.")
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: min(availableWidth - 24, 440))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if narrow, let subtitles, model.phase == .ready || model.phase == .capturing {
                    modePicker(subtitles)
                }
                controls
            }
        }
        .multilineTextAlignment(.center)
        .padding(8)
        .fixedSize()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .environment(\.colorScheme, .dark)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { onSizeChange($0) }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: compact ? 6 : 9) {
            action("Cancel", icon: "xmark", iconOnly: narrow || (compact && subtitles != nil), perform: model.cancel)
                .disabled(subtitles?.activity == .exporting || subtitles?.activity == .choosingFile)
            previewButton
            if case .adjusting = model.phase {
                resetButton
                action("Apply", icon: "checkmark", color: .accentColor, perform: model.applyBand)
            } else {
                if let subtitles { subtitleControls(subtitles) }
                if model.phase == .ready {
                    action(
                        "Start Capture", icon: "play.fill", color: .green, foreground: .black.opacity(0.88),
                        iconOnly: narrow && subtitles != nil, perform: model.start
                    )
                    .disabled(model.isBusy)
                } else {
                    action(
                        "Done", icon: "checkmark", color: .accentColor, iconOnly: narrow && subtitles != nil,
                        inProgress: model.phase == .finishing || subtitles?.activity == .exporting, perform: model.finish
                    )
                    .disabled(model.isBusy)
                }
            }
        }
    }

    private var previewButton: some View {
        Button(action: model.togglePreview) {
            HStack(spacing: 4) {
                Image(systemName: "photo.stack")
                if let subtitles {
                    Text(verbatim: "\(subtitles.session.stack.strips.count)").monospacedDigit()
                } else if !model.previewVisible, model.currentHeight > 0 {
                    Text(verbatim: "\(model.currentHeight) px").monospacedDigit()
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 32)
            .background(.white.opacity(model.previewVisible ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.previewVisible ? String(localized: "Hide Preview") : String(localized: "Show Preview"))
        .accessibilityLabel("Preview")
        .accessibilityAddTraits(model.previewVisible ? .isSelected : [])
    }

    private func modePicker(_ controller: SubtitleCaptureWindow) -> some View {
        Picker("Capture Mode", selection: Binding(get: { controller.mode }, set: { model.setMode($0) })) {
            Text("Manual").tag(SubtitleCaptureWindow.Mode.manual)
            Text("Automatic").tag(SubtitleCaptureWindow.Mode.automatic)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(model.isBusy)
        .fixedSize()
    }

    @ViewBuilder private func subtitleControls(_ controller: SubtitleCaptureWindow) -> some View {
        if !narrow { modePicker(controller) }
        if model.phase == .ready {
            resetButton
        } else {
            action("Subtitle Strip", icon: "crop", iconOnly: true, perform: model.adjustBand)
                .disabled(controller.activity != .idle)
        }
        Menu {
            Button("Retake First Frame", systemImage: "photo.badge.plus", action: controller.replaceFirstFrame)
                .disabled(!controller.session.stack.strips.isEmpty || controller.activity != .idle)
            Divider()
            Button("Copy", systemImage: "doc.on.doc", action: model.copy)
            Button("Save PNG…", systemImage: "square.and.arrow.down", action: model.savePNG)
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(width: 26, height: 32)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .help("More")
        .disabled(model.isBusy)
        if model.phase == .capturing {
            if controller.mode == .manual {
                action(
                    "Append Subtitle", icon: "plus", iconOnly: compact,
                    shortcut: KeyboardShortcuts.getShortcut(for: .appendSubtitle)?.description,
                    perform: controller.capture
                )
                .disabled(!controller.canCapture)
            } else if controller.activity == .scanning {
                action("Pause", icon: "pause.fill", iconOnly: compact, perform: controller.capture)
            } else {
                action("Resume", icon: "play.fill", iconOnly: compact, perform: controller.capture)
                    .disabled(!controller.canCapture)
            }
        }
    }

    private var resetButton: some View {
        action("Reset", icon: "arrow.counterclockwise", iconOnly: true) {
            guard let session = subtitles?.session else { return }
            session.band = SubtitleBand(frameHeight: session.stack.firstFrame.height)
        }
    }

    private func action(
        _ label: LocalizedStringKey, icon: String, color: Color = .white.opacity(0.15), foreground: Color = .white,
        iconOnly: Bool = false, shortcut: String? = nil, inProgress: Bool = false, perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: iconOnly ? 13 : 11, weight: .semibold))
                    .opacity(inProgress ? 0 : 1)
                    .overlay { if inProgress { ProgressView().controlSize(.small) } }
                if !iconOnly {
                    Text(label).font(.system(size: 13, weight: .medium))
                    if let shortcut { Text(shortcut).font(.callout).foregroundStyle(.secondary) }
                }
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, iconOnly ? 9 : (compact ? 10 : 14))
            .frame(height: 32)
            .background(color, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

struct LongCapturePreview: View {
    let model: LongCaptureModel

    var body: some View {
        VStack(spacing: 0) {
            if let subtitles = model.subtitles {
                SubtitlePreview(
                    session: subtitles.session,
                    editable: model.phase == .capturing && subtitles.activity == .idle,
                    compact: true
                )
            } else if let image = model.previewImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                VStack(spacing: 7) {
                    Image(systemName: "arrow.down.doc").font(.system(size: 20))
                    Text(model.statusText)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if model.subtitles != nil || model.previewImage != nil {
                Text(model.statusText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.bar)
            }
        }
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .environment(\.colorScheme, .dark)
    }
}
