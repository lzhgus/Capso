import AppKit
import Observation
import SharedKit
import SwiftUI

enum CaptureResultMetrics {
    static let panelSize = CGSize(width: 288, height: 200)
    static let mediaSize = CGSize(width: 268, height: 142)
    static let radius: CGFloat = 14
}

@MainActor
@Observable
final class CaptureDelivery {
    enum Action {
        case copy, save

        var title: String {
            self == .copy ? String(localized: "Copying…") : String(localized: "Saving…")
        }

        var success: String {
            self == .copy ? String(localized: "Copied") : String(localized: "Saved")
        }

        var failure: String {
            self == .copy ? String(localized: "Copy failed") : String(localized: "Save failed")
        }
    }

    struct Failure {
        let action: Action
        let reason: String?
        let destination: URL?
    }

    private(set) var active: Action?
    private(set) var succeeded: Action?
    private(set) var failure: Failure?
    var failed: Action? { failure?.action }
    var failureReason: String? { failure?.reason }
    private(set) var progress: Double?
    private var attempt = 0
    var isBusy: Bool { active != nil }

    @discardableResult
    func begin(_ action: Action) -> Int? {
        guard active == nil else { return nil }
        clearFailure()
        succeeded = nil
        active = action
        progress = nil
        attempt += 1
        return attempt
    }

    func update(_ value: Double, for id: Int) {
        guard id == attempt, isBusy, value.isFinite else { return }
        progress = min(1, max(progress ?? 0, value))
    }

    func finish(showSuccess: Bool = true) {
        succeeded = showSuccess ? active : nil
        active = nil
        progress = nil
    }

    func fail(_ reason: String? = nil, destination: URL? = nil) {
        guard let active else { return }
        failure = Failure(action: active, reason: reason, destination: destination)
        finish(showSuccess: false)
    }

    func cancel(restoring previous: Failure?) {
        finish(showSuccess: false)
        failure = previous
    }

    func retry(copy: () -> Void, save: () -> Void, saveAs: (() -> Void)?) {
        guard let failure else { return }
        switch failure.action {
        case .copy: copy()
        case .save:
            // Ask again before replacing a file that may have changed since the failed write.
            if failure.destination != nil { saveAs?() } else { save() }
        }
    }

    func clearSuccess() {
        succeeded = nil
    }

    func clearFailure() {
        failure = nil
    }
}

struct CaptureResultCard<Media: View, Caption: View, Actions: View>: View {
    var cardSize: QuickAccessCardSize = .default
    let delivery: CaptureDelivery
    var page: CapturePreviewPage?
    var confirmingDiscard = false
    var onSaveAs: (() -> Void)?
    var onBack: () -> Void = {}
    var onHoverChanged: (Bool) -> Void = { _ in }
    let onCopy: () -> Void
    let onSave: () -> Void
    let onClose: () -> Void
    var onKeep: () -> Void = {}
    var onDiscard: () -> Void = {}
    @ViewBuilder let media: () -> Media
    @ViewBuilder let caption: () -> Caption
    @ViewBuilder let actions: () -> Actions

    @State private var isHovering = false
    @FocusState private var isFocused: Bool
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    private var isCollapsed: Bool { page?.isCollapsed ?? false }
    private var revealed: Bool { !isCollapsed && (isHovering || (appearsActive && isFocused) || voiceOver) }
    private let shape = RoundedRectangle(cornerRadius: CaptureResultMetrics.radius, style: .continuous)
    private let mediaShape = RoundedRectangle(cornerRadius: 7, style: .continuous)

    var body: some View {
        let mediaSize = cardSize.thumbnailSize
        let panelSize = cardSize.panelSize
        VStack(spacing: 8) {
            media()
                .frame(width: mediaSize.width, height: mediaSize.height)
                .clipShape(mediaShape)
                .overlay(mediaShape.stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
                .disabled(delivery.isBusy || confirmingDiscard)
                .overlay(alignment: .topLeading) {
                    if cardSize == .small && !confirmingDiscard && !delivery.isBusy {
                        actions()
                            .opacity(revealed ? 1 : 0)
                            .allowsHitTesting(revealed)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let reason = delivery.failureReason, !confirmingDiscard {
                        Text(reason)
                            .font(.caption)
                            .lineLimit((page?.count ?? 1) > 1 ? 2 : 3)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.8), in: mediaShape)
                            .padding(.leading, 6)
                            .padding(.trailing, 38)
                            .padding(.top, (page?.count ?? 1) > 1 ? 36 : 6)
                            .help(reason)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let page, page.count > 1, !confirmingDiscard {
                        pageControls(page)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if confirmingDiscard {
                        discardPrompt
                    } else if revealed && !delivery.isBusy {
                        closeButton
                    }
                }
            if cardSize == .default {
                footer.frame(height: 34)
            }
        }
        .padding(8)
        .accessibilityHidden(isCollapsed)
        .frame(width: panelSize.width, height: panelSize.height)
        .background(.ultraThinMaterial, in: shape)
        .overlay(shape.stroke(Color.primary.opacity(revealed ? 0.14 : 0.08), lineWidth: 0.5))
        .overlay(alignment: .top) {
            if isCollapsed {
                collapsedGrabber
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: revealed)
        .onHover {
            isHovering = $0
            onHoverChanged($0)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .background {
            if !delivery.isBusy {
                Button {
                    EscapeKeyPressSwallower.shared.swallowRemainder(of: NSApp.currentEvent)
                    confirmingDiscard ? onKeep() : onClose()
                } label: { EmptyView() }
                .keyboardShortcut(.escape, modifiers: [])
                .frame(width: 0, height: 0)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    private var collapsedGrabber: some View {
        Button {
            page?.onExpand?()
        } label: {
            Capsule()
                .fill(Color.primary.opacity(0.35))
                .frame(width: 36, height: 4)
                .frame(maxWidth: .infinity)
                .frame(height: CaptureResultPanel.collapsedPeekHeight, alignment: .top)
                .padding(.top, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Click or swipe up to show")
        .accessibilityLabel(Text("Show screenshot"))
    }

    private func pageControls(_ page: CapturePreviewPage) -> some View {
        HStack(spacing: 0) {
            Button { page.select?(page.index - 1) } label: {
                Label("Newer previews", systemImage: "chevron.left").frame(width: 24, height: 24)
            }
            .disabled(page.index == 0)
            Text("\(page.index + 1) / \(page.count)").monospacedDigit()
            Button { page.select?(page.index + 1) } label: {
                Label("Older previews", systemImage: "chevron.right").frame(width: 24, height: 24)
            }
            .disabled(page.index == page.count - 1)
        }
        .font(.system(size: 11, weight: .semibold))
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .background(.regularMaterial, in: Capsule())
        .padding(7)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.primary.opacity(0.78))
                .frame(width: 24, height: 24)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .padding(7)
        .help("Close")
        .accessibilityLabel("Close")
    }

    private var discardPrompt: some View {
        VStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text("Discard unsaved recording?").font(.headline)
            Text("This will delete the original recording.").font(.callout)
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.8), in: mediaShape)
    }

    private func failureActions(_ failed: CaptureDelivery.Action) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(failed.failure).font(.callout).lineLimit(2)
            Spacer(minLength: 0)
            if failed == .save, delivery.failure?.destination == nil, let onSaveAs {
                Button(action: onSaveAs) {
                    Label("Save As…", systemImage: "folder").labelStyle(.iconOnly)
                }
                .help("Save As…")
            }
            Button { delivery.retry(copy: onCopy, save: onSave, saveAs: onSaveAs) } label: {
                Label("Retry", systemImage: "arrow.clockwise")
            }
            .help("Retry")
            Button {
                delivery.clearFailure()
                onBack()
            } label: {
                Label("Back", systemImage: "chevron.backward")
            }
            .help("Back")
        }
    }

    @ViewBuilder
    private var footer: some View {
        if confirmingDiscard {
            HStack(spacing: 8) {
                Button("Discard", role: .destructive, action: onDiscard)
                Spacer(minLength: 0)
                Button("Keep", action: onKeep).keyboardShortcut(.defaultAction)
                Button("Save", action: onSave)
                    .keyboardShortcut("s", modifiers: .command)
            }
            .controlSize(.small)
        } else if let active = delivery.active {
            HStack(spacing: 8) {
                if let progress = delivery.progress {
                    Text(active.title)
                    ProgressView(value: progress).progressViewStyle(.linear)
                    Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                    Text(active.title)
                }
            }
            .font(.callout)
            .padding(.horizontal, 6)
        } else if let succeeded = delivery.succeeded {
            Label(succeeded.success, systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
                .task {
                    try? await Task.sleep(for: .seconds(1.2))
                    if !Task.isCancelled { delivery.clearSuccess() }
                }
        } else if let failed = delivery.failed {
            ViewThatFits(in: .horizontal) {
                failureActions(failed).labelStyle(.titleOnly)
                failureActions(failed).labelStyle(.iconOnly)
            }
            .controlSize(.small)
        } else {
            ZStack {
                caption()
                    .opacity(revealed ? 0 : 1)
                    .accessibilityHidden(revealed && !voiceOver)
                actions()
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .opacity(revealed ? 1 : 0)
                    .allowsHitTesting(revealed)
            }
        }
    }
}

struct CaptureResultCaption: View {
    let saved: Bool
    let metadata: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Label {
                Text(saved ? String(localized: "Captured") : String(localized: "Unsaved"))
                    .font(.system(size: 13, weight: .semibold))
            } icon: {
                Image(systemName: saved ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(saved ? Color.green : .orange)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                Text(metadata)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .fixedSize()
                Text(metadata)
                    .font(.system(size: 10, weight: .medium).monospacedDigit().width(.condensed))
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(.secondary)
            .help(metadata)
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
    }
}

struct CaptureResultTool: View {
    let icon: String
    var primary = false
    var succeeded = false
    var hovered = false

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 14, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(primary ? .white : succeeded ? .green : Color.primary.opacity(hovered ? 0.96 : 0.78))
            .frame(width: 29, height: 28)
            .background(
                primary ? Color.accentColor.opacity(hovered ? 0.96 : 0.88) : Color.primary.opacity(hovered ? 0.12 : 0),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
    }
}
