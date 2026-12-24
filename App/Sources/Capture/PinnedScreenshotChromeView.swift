import AppKit
import SwiftUI

@MainActor
final class PinnedScreenshotChromeView: NSView {
    enum ActionBarMode: Equatable {
        case hidden
        case compact
        case full
    }

    static let horizontalActionBarInset: CGFloat = 10
    static let minActionBarHeight: CGFloat = 100

    let closeButton: NSButton = FloatingChromeButton()
    let lockButton: NSButton = FloatingChromeButton()
    let zoomBadge = NSTextField(labelWithString: "100%")

    private let actionBarModel = FloatingScreenshotActionBarModel()
    internal let actionBarHost: NSHostingView<FloatingScreenshotActionBar>
    private var isHovered = false
    private var isKeyboardFocused = false
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var actionBarMode: ActionBarMode = .hidden

    override var isFlipped: Bool { true }

    var isLocked = false {
        didSet {
            actionBarModel.isLocked = isLocked
            updateLockButton()
            updateActionBarVisibility(animated: false)
        }
    }

    var isPinned = true {
        didSet {
            actionBarModel.isPinned = isPinned
            lockButton.isHidden = !isPinned
            updateActionBarVisibility(animated: false)
        }
    }

    internal var isActionBarVisible: Bool {
        !actionBarHost.isHidden && actionBarHost.alphaValue > 0.01
    }

    var actionBarFrameForTesting: NSRect {
        actionBarHost.frame
    }

    var actionBarFittingSizeForTesting: NSSize {
        actionBarHost.fittingSize
    }

    static func estimatedActionBarWidth(secondaryCount: Int, compact: Bool) -> CGFloat {
        if compact && secondaryCount > 0 {
            // [Pin] | [Copy] [Save] [⋯] at 26pt each + 1 divider (5pt) + 4 gaps (2pt) + 10pt horizontal padding.
            return 4 * 26 + 5 + 4 * 2 + 10
        }
        let buttonCount = 3 + secondaryCount
        let dividerCount = secondaryCount > 0 ? 2 : 1
        let itemCount = buttonCount + dividerCount
        return CGFloat(buttonCount) * 28 + CGFloat(dividerCount) * 5 + CGFloat(max(0, itemCount - 1)) * 2 + 10
    }

    static func preferredActionBarMode(boundsSize: CGSize, secondaryCount: Int) -> ActionBarMode {
        guard boundsSize.height >= minActionBarHeight else { return .hidden }
        let availableWidth = boundsSize.width - horizontalActionBarInset * 2
        if availableWidth >= estimatedActionBarWidth(secondaryCount: secondaryCount, compact: false) {
            return .full
        }
        if secondaryCount > 0 && availableWidth >= estimatedActionBarWidth(secondaryCount: secondaryCount, compact: true) {
            return .compact
        }
        return .hidden
    }

    private var secondaryActionCount: Int {
        [
            actionBarModel.onAnnotate != nil,
            actionBarModel.onOCR != nil,
            actionBarModel.onTranslate != nil,
        ].filter { $0 }.count
    }

    func configureActions(
        onPinToggle: @escaping () -> Void,
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onAnnotate: (() -> Void)?,
        onOCR: (() -> Void)?,
        onTranslate: (() -> Void)?
    ) {
        actionBarModel.onPinToggle = onPinToggle
        actionBarModel.onCopy = onCopy
        actionBarModel.onSave = onSave
        actionBarModel.onAnnotate = onAnnotate
        actionBarModel.onOCR = onOCR
        actionBarModel.onTranslate = onTranslate
        actionBarHost.rootView = FloatingScreenshotActionBar(model: actionBarModel)
        actionBarHost.invalidateIntrinsicContentSize()
        layoutActionBar()
        updateActionBarVisibility(animated: false)
    }

    private func updateLockButton() {
        let name = isLocked ? "lock.fill" : "lock.open.fill"
        let action = isLocked
            ? String(localized: "Disable Click-Through")
            : String(localized: "Enable Click-Through")
        let tooltip = isLocked
            ? String(localized: "Disable Click-Through — interact with this pin again")
            : String(localized: "Enable Click-Through — let clicks pass through this pin")
        let state = isLocked
            ? String(localized: "Click-Through On")
            : String(localized: "Click-Through Off")
        lockButton.image = Self.symbol(name)
        if let chromeButton = lockButton as? FloatingChromeButton {
            chromeButton.customTintColor = isLocked ? .systemBlue : nil
        } else {
            lockButton.contentTintColor = isLocked ? .systemBlue : .floatingChromeInk
        }
        lockButton.toolTip = tooltip
        lockButton.setAccessibilityLabel(action)
        lockButton.setAccessibilityValue(state)
    }

    override init(frame frameRect: NSRect) {
        actionBarHost = NSHostingView(rootView: FloatingScreenshotActionBar(model: actionBarModel))
        actionBarHost.sizingOptions = []
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        updateLockButton()
        lockButton.frame = NSRect(x: 12, y: 12, width: 32, height: 32)
        addSubview(lockButton)

        closeButton.image = Self.symbol("xmark")
        closeButton.setAccessibilityLabel(String(localized: "Close"))
        closeButton.toolTip = String(localized: "Close")
        closeButton.frame = NSRect(x: frameRect.width - 44, y: 12, width: 32, height: 32)
        closeButton.autoresizingMask = [.minXMargin]
        addSubview(closeButton)

        zoomBadge.alignment = .center
        zoomBadge.font = .systemFont(ofSize: 14, weight: .bold)
        zoomBadge.textColor = .white
        zoomBadge.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        zoomBadge.drawsBackground = true
        zoomBadge.isBordered = false
        zoomBadge.isBezeled = false
        zoomBadge.isEditable = false
        zoomBadge.wantsLayer = true
        zoomBadge.layer?.cornerRadius = 14
        zoomBadge.layer?.masksToBounds = true
        zoomBadge.frame = NSRect(x: frameRect.midX - 34, y: 14, width: 68, height: 28)
        zoomBadge.autoresizingMask = [.minXMargin, .maxXMargin]
        zoomBadge.alphaValue = 0
        addSubview(zoomBadge, positioned: .below, relativeTo: lockButton)

        actionBarHost.wantsLayer = true
        actionBarHost.layer?.backgroundColor = NSColor.clear.cgColor
        actionBarHost.alphaValue = 0
        actionBarHost.isHidden = true
        addSubview(actionBarHost)
        layoutActionBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func layout() {
        super.layout()
        layoutActionBar()
        updateActionBarVisibility(animated: false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Keep transparent areas click-through so dragging, resizing, zoom, and
        // context menus pass straight to the screenshot panel underneath.
        if !lockButton.isHidden, lockButton.frame.contains(point) {
            return lockButton
        }
        if !closeButton.isHidden, closeButton.frame.contains(point) {
            return closeButton
        }
        if !actionBarHost.isHidden, actionBarHost.alphaValue > 0.01, actionBarHost.frame.contains(point) {
            let localPoint = convert(point, to: actionBarHost)
            return actionBarHost.hitTest(localPoint)
        }
        return nil
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    func setHovered(_ hovered: Bool, animated: Bool? = nil) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateActionBarVisibility(animated: animated ?? !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func setKeyboardFocused(_ focused: Bool, animated: Bool? = nil) {
        guard isKeyboardFocused != focused else { return }
        isKeyboardFocused = focused
        updateActionBarVisibility(animated: animated ?? !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func setActionBarCompact(_ compact: Bool) {
        guard actionBarModel.isCompact != compact else { return }
        actionBarModel.isCompact = compact
        actionBarHost.rootView = FloatingScreenshotActionBar(model: actionBarModel)
        actionBarHost.invalidateIntrinsicContentSize()
    }

    @discardableResult
    private func layoutActionBar() -> ActionBarMode {
        let secondaryCount = secondaryActionCount
        let availableWidth = max(0, bounds.width - Self.horizontalActionBarInset * 2)
        var mode = Self.preferredActionBarMode(boundsSize: bounds.size, secondaryCount: secondaryCount)

        if mode != .hidden {
            setActionBarCompact(mode == .compact)
            actionBarHost.layoutSubtreeIfNeeded()
            var fitting = actionBarHost.fittingSize
            if mode == .full && fitting.width > availableWidth + 1 && secondaryCount > 0 {
                mode = .compact
                setActionBarCompact(true)
                actionBarHost.layoutSubtreeIfNeeded()
                fitting = actionBarHost.fittingSize
            }
            if fitting.width > availableWidth + 1 {
                mode = .hidden
            } else {
                let width = ceil(fitting.width)
                let height: CGFloat = 34
                let x = (bounds.width - width) / 2
                let y = max(52, bounds.height - height - 12)
                actionBarHost.frame = NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
            }
        }

        actionBarMode = mode
        return mode
    }

    private func updateActionBarVisibility(animated: Bool) {
        let mode = layoutActionBar()
        let shouldShow = !isLocked && mode != .hidden && (isHovered || !isPinned || isKeyboardFocused)
        if shouldShow {
            actionBarHost.isHidden = false
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    actionBarHost.animator().alphaValue = 1
                }
            } else {
                actionBarHost.alphaValue = 1
            }
        } else {
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.15
                    actionBarHost.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.actionBarHost.alphaValue < 0.05 else { return }
                        self.actionBarHost.isHidden = true
                    }
                })
            } else {
                actionBarHost.alphaValue = 0
                actionBarHost.isHidden = true
            }
        }
    }

    private static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .semibold))
    }

    func showZoom(_ scalePercent: Int) {
        zoomBadge.stringValue = "\(scalePercent)%"
        zoomBadge.alphaValue = 1

        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                zoomBadge.animator().alphaValue = 1
            }
        }

        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideZoomBadge), object: nil)
        perform(#selector(hideZoomBadge), with: nil, afterDelay: 0.9)
    }

    @objc private func hideZoomBadge() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            zoomBadge.alphaValue = 0
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            zoomBadge.animator().alphaValue = 0
        }
    }
}

@MainActor
@Observable
final class FloatingScreenshotActionBarModel {
    var isPinned = true
    var isLocked = false
    var isCompact = false
    @ObservationIgnored var onPinToggle: (() -> Void)?
    @ObservationIgnored var onCopy: (() -> Void)?
    @ObservationIgnored var onSave: (() -> Void)?
    @ObservationIgnored var onAnnotate: (() -> Void)?
    @ObservationIgnored var onOCR: (() -> Void)?
    @ObservationIgnored var onTranslate: (() -> Void)?

    var hasSecondaryActions: Bool {
        onAnnotate != nil || onOCR != nil || onTranslate != nil
    }
}

struct FloatingScreenshotActionBar: View {
    let model: FloatingScreenshotActionBarModel

    private var buttonWidth: CGFloat {
        model.isCompact ? 26 : 28
    }

    var body: some View {
        HStack(spacing: 2) {
            actionButton(
                symbol: model.isPinned ? "pin.fill" : "pin",
                label: model.isPinned ? String(localized: "Unpin") : String(localized: "Pin to Screen"),
                tint: model.isPinned ? Color(nsColor: .systemBlue) : nil
            ) {
                model.onPinToggle?()
            }

            if !model.isCompact && model.hasSecondaryActions {
                divider

                if let onAnnotate = model.onAnnotate {
                    actionButton(
                        symbol: "pencil.tip.crop.circle",
                        label: String(localized: "Annotate"),
                        action: onAnnotate
                    )
                }
                if let onOCR = model.onOCR {
                    actionButton(
                        symbol: "text.viewfinder",
                        label: String(localized: "Extract Text"),
                        action: onOCR
                    )
                }
                if let onTranslate = model.onTranslate {
                    actionButton(
                        symbol: "character.bubble",
                        label: String(localized: "Translate"),
                        action: onTranslate
                    )
                }
            }

            divider

            actionButton(
                symbol: "doc.on.doc",
                label: String(localized: "Copy")
            ) {
                model.onCopy?()
            }
            actionButton(
                symbol: "square.and.arrow.down",
                label: String(localized: "Save"),
                primary: true
            ) {
                model.onSave?()
            }

            if model.isCompact && model.hasSecondaryActions {
                compactOverflowMenu
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color(nsColor: .floatingChromeBorder), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
    }

    private var compactOverflowMenu: some View {
        FloatingBarOverflowMenu(width: buttonWidth) {
            if let onAnnotate = model.onAnnotate {
                Button(action: onAnnotate) {
                    Label(String(localized: "Annotate"), systemImage: "pencil.tip.crop.circle")
                }
            }
            if let onOCR = model.onOCR {
                Button(action: onOCR) {
                    Label(String(localized: "Extract Text"), systemImage: "text.viewfinder")
                }
            }
            if let onTranslate = model.onTranslate {
                Button(action: onTranslate) {
                    Label(String(localized: "Translate"), systemImage: "character.bubble")
                }
            }
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(width: 1, height: 14)
            .padding(.horizontal, 2)
    }

    private func actionButton(
        symbol: String,
        label: String,
        primary: Bool = false,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        FloatingBarIconButton(
            symbol: symbol,
            label: label,
            width: buttonWidth,
            primary: primary,
            tint: tint,
            action: action
        )
    }
}

private struct FloatingBarIconButton: View {
    let symbol: String
    let label: String
    var width: CGFloat = 28
    var primary = false
    var tint: Color?
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: width < 28 ? 12 : 13, weight: .medium))
                .foregroundStyle(primary ? Color.white : (tint ?? Color.primary.opacity(hovered ? 1 : 0.85)))
                .frame(width: width, height: 26)
                .background(
                    primary
                        ? Color.accentColor.opacity(hovered ? 0.96 : 0.88)
                        : Color.primary.opacity(hovered ? 0.12 : 0),
                    in: Capsule()
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

private struct FloatingBarOverflowMenu<Content: View>: View {
    let width: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        Menu {
            content()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary.opacity(hovered ? 1 : 0.85))
                .frame(width: width, height: 26)
                .background(Color.primary.opacity(hovered ? 0.12 : 0), in: Capsule())
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .accessibilityLabel(Text("More actions"))
        .help(Text("More actions"))
    }
}
