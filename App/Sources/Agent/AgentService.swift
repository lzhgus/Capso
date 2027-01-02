import AgentKit
import AVKit
import AppKit
import CaptureKit
import HistoryKit
import OCRKit
import SharedKit

@MainActor
final class AgentService {
    private(set) var recordings: RecordingTools?
    private let coordinator: RecordingCoordinator?
    private let exportDirectory: URL?
    private let defaults: UserDefaults
    private var mediaObserver: NSObjectProtocol?
    private var historyObservation: NSKeyValueObservation?
    let approvals: ApprovalCenter
    let runtime: AgentRuntime
    let history: HistoryCoordinator
    static let approvalsChanged = Notification.Name("agentApprovalsChanged")
    private let onEnable: @MainActor () -> Void
    private var observation: NSKeyValueObservation?

    init(history: HistoryCoordinator, bundleID: String, defaults: UserDefaults = .standard,
         support: URL? = nil, approvalStore: (any ApprovalStore)? = nil,
         coordinator: RecordingCoordinator? = nil,
         onEnable: @escaping @MainActor () -> Void,
         busy: @escaping @MainActor @Sendable () -> Bool) {
        self.history = history
        self.onEnable = onEnable
        self.coordinator = coordinator
        self.defaults = defaults
        exportDirectory = try? AgentEndpoint(bundleID: bundleID, support: support).directory.appendingPathComponent("exports")
        let approvals = ApprovalCenter(
            store: approvalStore ?? KeychainApprovalStore(bundleID: bundleID),
            shouldDefer: { busy() || NSApp.modalWindow != nil },
            didChange: {
                Task { @MainActor in NotificationCenter.default.post(name: Self.approvalsChanged, object: nil) }
            },
            uploadPrompt: { await ConsentPanel(upload: $0).ask() },
            recordingPrompt: { await ConsentPanel(recording: $0).ask() }
        ) { name, identity in
            await ConsentPanel(name: name, identity: identity).ask()
        }
        self.approvals = approvals
        runtime = AgentRuntime {
            let endpoint = try AgentEndpoint(bundleID: bundleID, support: support)
            let tools = CaptureTools(source: Self.source(history: history, defaults: defaults))
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
            return try AgentListener(endpoint: endpoint, approvals: approvals, tools: tools, version: version,
                                     windows: Self.windowSource(history: history, bundleID: bundleID, busy: busy),
                                     recordings: coordinator?.agentTools,
                                     uploads: Self.uploadHost(history: history, defaults: defaults))
        }
        observation = defaults.observe(\.agentHistoryStart, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.applySetting() }
        }
        let enabled = history.settings.aiAgentsEnabled
        if enabled {
            enableRecordings()
        } else if let exportDirectory, FileManager.default.fileExists(atPath: exportDirectory.path) {
            // A previously delivered file may still be present after an interrupted shutdown.
            coordinator?.recordingTools(history: history, exportDirectory: exportDirectory).interrupt(.disabled)
        }
        runtime.update(enabled: enabled)
    }

    private func enableRecordings() {
        guard let coordinator else { return }
        let tools = recordings ?? coordinator.recordingTools(history: history, exportDirectory: exportDirectory)
        recordings = tools
        coordinator.agentTools = tools
        history.onRecordingRevoked = { [weak tools] in tools?.revoke(entry: $0, deleted: $1) }
        mediaObserver = NotificationCenter.default.addObserver(forName: ForegroundMedia.changed, object: nil, queue: nil) {
            [weak tools] _ in Task { @MainActor in tools?.foregroundChanged() }
        }
        historyObservation = defaults.observe(\.historyEnabled, options: [.new]) { _, change in
            if change.newValue == false { Task { @MainActor in tools.interrupt(.historyOff) } }
        }
    }

    private func stopObservingRecordings() {
        if let mediaObserver { NotificationCenter.default.removeObserver(mediaObserver) }
        mediaObserver = nil
        historyObservation?.invalidate()
        historyObservation = nil
    }

    func setEnabled(_ enabled: Bool) {
        history.settings.aiAgentsEnabled = enabled
        applySetting()
    }

    private func applySetting() {
        let enabled = history.settings.aiAgentsEnabled
        guard runtime.enabled != enabled else { return }
        if enabled {
            enableRecordings()
            onEnable()
        } else {
            recordings?.interrupt(.disabled)
            stopObservingRecordings()
        }
        runtime.update(enabled: enabled)
    }

    func stop() {
        recordings?.interrupt(.quit)
        stopObservingRecordings()
        observation?.invalidate()
        observation = nil
        runtime.update(enabled: false)
    }

    func emptyHistory() async -> (start: Date, hidden: Int)? {
        guard history.recordsAnnotations, let start = history.settings.agentHistoryStart else { return nil }
        var hidden = 0
        for entry in history.availableScreenshots() where [.area, .fullscreen, .window].contains(entry.captureMode) {
            if Task.isCancelled { return nil }
            if entry.createdAt < start.addingTimeInterval(-0.001) {
                hidden += 1
                continue
            }
            do {
                _ = try await history.agentCapture(id: entry.id)
                return nil
            } catch .beforeActivation {
                hidden += 1
            } catch { continue }
        }
        return (start, hidden)
    }

    static func source(history: HistoryCoordinator, defaults: UserDefaults = .standard) -> CaptureSource {
        CaptureSource(policy: { @MainActor in
            guard let start = history.settings.agentHistoryStart else { throw AgentFailure.disabled }
            guard history.recordsAnnotations else { throw AgentFailure.historyDisabled }
            let hide = defaults.object(forKey: "agentHideCredentials") as? Bool ?? true
            return CapturePolicy(enabledSince: start, hideCredentials: hide)
        }, candidates: { @MainActor in
            history.availableScreenshots().map {
                CaptureInfo(id: $0.id, date: $0.createdAt, mode: $0.captureMode.rawValue,
                            app: $0.sourceAppName, title: $0.sourceWindowTitle)
            }
        }, read: { id in
            let capture: AgentCapture
            do {
                capture = try await history.agentCapture(id: id)
            } catch let error as AgentReadError {
                switch error {
                case .disabled: throw AgentFailure.disabled
                case .historyDisabled: throw AgentFailure.historyDisabled
                case .beforeActivation: throw AgentFailure.old
                case .editing: throw AgentFailure.editing
                case .unsupportedMode: throw AgentFailure.unsupported
                case .notFound: throw AgentFailure.notFound
                case .missingImage, .missingAnnotations, .invalidFiles, .unavailable, .storageFailure:
                    throw AgentFailure.unavailable
                }
            }
            guard let data = try? Data(contentsOf: capture.imageURL) else { throw AgentFailure.unavailable }
            return AuthorizedImage(bytes: data, annotations: capture.annotations, isOriginal: capture.isOriginal)
        }, recognizeFrame: { image in
            try await TextRecognizer.recognize(image: image, detectURLs: false, usesLanguageCorrection: false).map {
                RecognizedLine(text: $0.text, bounds: $0.boundingBox)
            }
        }, recognize: { image in
            try await OCRProcessFallback.recognize(image: image, detectURLs: false, usesLanguageCorrection: false).map {
                RecognizedLine(text: $0.text, bounds: $0.boundingBox)
            }
        })
    }

    private static func windowSource(history: HistoryCoordinator, bundleID: String,
                                     busy: @escaping @MainActor @Sendable () -> Bool) -> WindowSource {
        WindowSource(bundleID: bundleID, permitted: { CGPreflightScreenCaptureAccess() }, busy: busy, windows: {
            try await ContentEnumerator.windows().map(AgentWindow.init)
        }, capture: { @MainActor id, agent, policy, validate in
            AppDelegate.shared?.ocrCoordinator?.dismissCaptureToast()
            let result: CaptureResult
            do {
                result = try await ScreenCaptureManager.captureWindow(
                    windowID: id, includeShadow: false, showsCursor: false,
                    validateVisibleWindow: { try await validate(AgentWindow($0)) }
                )
            } catch let failure as AgentFailure {
                throw failure
            } catch CaptureError.windowNotFound {
                throw AgentFailure.windowUnavailable
            } catch {
                throw CGPreflightScreenCaptureAccess() ? AgentFailure.captureFailed : .screenPermission
            }

            let pixels = CGSize(width: result.image.width, height: result.image.height)
            return WindowSource.Frame(pixels: pixels, scale: result.pixelScale) { @MainActor in
                CaptureCoordinator.announceAgentCapture(
                    agent: agent, app: result.appName ?? result.appBundleIdentifier ?? "",
                    displayID: result.displayID, playSound: history.settings.playShutterSound
                )
                return try await Self.saveWindow(result, agent: agent, policy: policy, history: history)
            }
        })
    }

    static func saveWindow(_ result: CaptureResult, agent: String, policy: CapturePolicy,
                           history: HistoryCoordinator) async throws -> UUID {
        guard history.settings.agentHistoryStart == policy.enabledSince else { throw AgentFailure.disabled }
        guard history.recordsAnnotations else { throw AgentFailure.historyDisabled }
        guard let entryID = await history.saveAgentWindow(result, agentName: agent) else {
            throw AgentFailure.saveFailed
        }
        return entryID
    }

    /// The bridge never enters the application lifecycle or owns capture permissions.
    static func runBridge() -> Never {
        let settings = AppSettings()
        guard let id = Bundle.main.bundleIdentifier,
              let endpoint = try? AgentEndpoint(bundleID: id) else { exit(1) }
        let url = Bundle.main.bundleURL
        DispatchQueue.global(qos: .userInitiated).async {
            let bridge = AgentBridge(endpoint: endpoint, enabled: { settings.aiAgentsEnabled }) {
                DispatchQueue.main.async {
                    let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                    guard !running.contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) else { return }
                    let options = NSWorkspace.OpenConfiguration()
                    options.activates = false
                    options.arguments = ["--agent-launch"]
                    NSWorkspace.shared.openApplication(at: url, configuration: options) { _, _ in }
                }
            }
            do {
                try bridge.run()
                exit(settings.aiAgentsEnabled ? 0 : 1)
            } catch {
                exit(1)
            }
        }
        dispatchMain()
    }
}

extension AgentWindow {
    init(_ info: WindowInfo) {
        self.init(id: info.id, pid: info.ownerPID, bundleID: info.appBundleIdentifier, app: info.appName,
                  title: info.title, size: info.frame.size, onScreen: info.isOnScreen)
    }
}

private extension UserDefaults {
    @objc dynamic var historyEnabled: Bool { object(forKey: "historyEnabled") as? Bool ?? true }
    @objc dynamic var agentHistoryStart: Date? { object(forKey: "agentHistoryStart") as? Date }
}

@MainActor
final class ConsentPanel: NSPanel, NSWindowDelegate {
    private var answer: CheckedContinuation<ApprovalChoice, Never>?

    private var player: AVPlayer?
    private var playback: NSKeyValueObservation?
    private var screenshot: NSImage?
    private var compact: (view: NSView, frame: NSRect, deny: NSButtonCell)?

    private init(nonactivating: Bool = false) {
        var style: NSWindow.StyleMask = [.titled, .fullSizeContentView]
        if nonactivating { style.insert(.nonactivatingPanel) }
        super.init(contentRect: .zero, styleMask: style, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        delegate = self
    }

    convenience init(upload: UploadConsent) {
        self.init(nonactivating: true)
        identifier = NSUserInterfaceItemIdentifier("AgentUploadConsent")
        let deny = NSButton(title: String(localized: "Deny"), target: self, action: #selector(reject))
        let send = NSButton(title: String(localized: "Upload"), target: self, action: #selector(once))
        title = String(localized: "“\(upload.agent)” wants to share this file")
        let buttons = NSStackView(views: [send, deny])
        buttons.distribution = .fillEqually
        let width: CGFloat = max(420, buttons.fittingSize.width)
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true
        func label(_ text: String, font: NSFont = .systemFont(ofSize: 13)) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = font
            field.preferredMaxLayoutWidth = width
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            return field
        }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22)
        stack.addArrangedSubview(label(title, font: .boldSystemFont(ofSize: 16)))
        let preview: NSView
        if upload.duration != nil {
            let video = AVPlayerView()
            let item = AVPlayerItem(url: upload.file)
            send.isEnabled = false
            playback = item.observe(\.status, options: [.initial, .new]) { [weak send] item, _ in
                let ready = item.status == .readyToPlay
                Task { @MainActor in send?.isEnabled = ready }
            }
            player = AVPlayer(playerItem: item)
            player?.allowsExternalPlayback = false
            video.player = player
            video.controlsStyle = .inline
            video.allowsPictureInPicturePlayback = false
            preview = video
        } else {
            let image = NSButton(title: "", target: self, action: #selector(enlarge))
            image.isBordered = false
            image.imagePosition = .imageOnly
            image.imageScaling = .scaleProportionallyUpOrDown
            screenshot = NSImage(contentsOf: upload.file)
            image.image = screenshot
            image.setAccessibilityLabel(String(localized: "Click to enlarge"))
            image.isEnabled = screenshot != nil
            send.isEnabled = image.isEnabled
            preview = image
        }
        preview.widthAnchor.constraint(equalToConstant: width).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 250).isActive = true
        stack.addArrangedSubview(preview)
        var choices = [deny]
        if let image = preview as? NSButton {
            let zoom = NSButton(title: String(localized: "Click to enlarge"), target: self, action: #selector(enlarge))
            zoom.isBordered = false
            zoom.contentTintColor = .linkColor
            zoom.font = .systemFont(ofSize: 13, weight: .medium)
            zoom.image = NSImage(systemSymbolName: "plus.magnifyingglass", accessibilityDescription: nil)
            zoom.imagePosition = .imageLeading
            zoom.isEnabled = image.isEnabled
            stack.setCustomSpacing(4, after: preview)
            stack.addArrangedSubview(zoom)
            choices.append(zoom)
        }
        stack.addArrangedSubview(label(String(localized: "Uploading to Capso Cloud creates a public link. Anyone with the link can view this file.")))
        if upload.duration != nil {
            stack.addArrangedSubview(label(String(localized: "Only some frames were checked for credentials. Please watch the video before uploading.")))
        }
        stack.addArrangedSubview(buttons)
        install(stack, choices: choices + [send], deny: deny)
    }

    // Keep the original approval task and deadline while inspecting the same masked pixels.
    @objc private func enlarge() {
        guard compact == nil, let screenshot, let pixels = screenshot.representations.first,
              let contentView, let deny = defaultButtonCell else { return }
        compact = (contentView, frame, deny)
        defaultButtonCell = nil
        let size = NSSize(width: pixels.pixelsWide, height: pixels.pixelsHigh)
        let image = NSImageView(image: screenshot)
        image.imageScaling = .scaleAxesIndependently
        image.setFrameSize(size)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.1
        scroll.maxMagnification = 4
        scroll.documentView = image

        let back = NSButton(title: String(localized: "Back"), target: self, action: #selector(shrink))
        let stack = NSStackView(views: [scroll, back])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? frame
        scroll.widthAnchor.constraint(equalToConstant: min(visible.width - 64, max(420, size.width))).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: min(visible.height - 112, max(250, size.height))).isActive = true
        self.contentView = stack
        setContentSize(stack.fittingSize)
        setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2))
        layoutIfNeeded()
        image.scroll(NSPoint(x: 0, y: max(0, size.height - scroll.contentSize.height)))
        makeFirstResponder(back)
    }

    @objc private func shrink() {
        guard let compact else { return }
        self.compact = nil
        contentView = compact.view
        setFrame(compact.frame, display: true)
        defaultButtonCell = compact.deny
        makeFirstResponder(compact.deny.controlView)
    }

    convenience init(recording consent: RecordingConsent) {
        self.init()
        title = String(localized: "“\(consent.agent)” wants to record a window")
        let deny = NSButton(title: String(localized: "Deny"), target: self, action: #selector(reject))
        let allow = NSButton(title: String(localized: "Allow Recording"), target: self, action: #selector(once))
        let buttons = NSStackView(views: [allow, deny])
        buttons.distribution = .fillEqually
        let width = max(360, buttons.fittingSize.width)
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true
        func label(_ value: String, _ font: NSFont, inset: CGFloat = 0) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: value)
            field.font = font
            field.preferredMaxLayoutWidth = width - inset
            field.widthAnchor.constraint(equalToConstant: width - inset).isActive = true
            return field
        }
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.widthAnchor.constraint(equalToConstant: 42).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 42).isActive = true
        icon.imageScaling = .scaleProportionallyUpOrDown
        let heading = NSStackView(views: [icon, label(title, .boldSystemFont(ofSize: 16), inset: 50)])
        let app = ApprovalCenter.cleanLabel(consent.window.app)
        let window = ApprovalCenter.cleanLabel(consent.window.title)
        let info = NSStackView(views: [label(app, .boldSystemFont(ofSize: 13), inset: 24),
                                       label(window, .systemFont(ofSize: 12), inset: 24)])
        info.orientation = .vertical
        info.spacing = 3
        info.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        info.wantsLayer = true
        info.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        info.layer?.cornerRadius = 8
        let limit = Duration.seconds(consent.seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
        let body = String(localized: "Only this window, for up to \(limit), without audio. The video and frames may be sent to this agent’s service provider.")
        let stack = NSStackView(views: [heading, info, label(body, .systemFont(ofSize: 13))])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22)
        stack.addArrangedSubview(label(String(localized: "Videos already shared can’t be recalled."), .systemFont(ofSize: 13)))
        if let purpose = consent.purpose {
            stack.addArrangedSubview(label(String(localized: "Purpose provided by the agent: \(purpose)"), .systemFont(ofSize: 13)))
        }
        let timeout = label(String(localized: "Automatically denied after 45 seconds without a response."), .systemFont(ofSize: 11))
        timeout.textColor = .secondaryLabelColor
        stack.addArrangedSubview(timeout)
        stack.addArrangedSubview(buttons)
        install(stack, choices: [deny, allow], deny: deny)
    }

    convenience init(name: String, identity: AgentIdentity, bundle: Bundle = .main) {
        self.init()
        let title: String
        if let known = identity.signer?.knownClient {
            title = String(localized: "Allow “\(known)” to use Capso?", bundle: bundle)
        } else {
            let label = ApprovalCenter.cleanLabel(name)
            title = String(localized: "Allow the agent calling itself “\(label)” to use Capso?", bundle: bundle)
        }
        self.title = title
        let signature = identity.signer.map { signer in
            if let name = signer.developerName {
                return String(localized: "Verified signature: \(name)", bundle: bundle)
            }
            return String(localized: "Development signature: \(signer.team)", bundle: bundle)
        } ?? String(localized: "Unverified signature", bundle: bundle)
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityLabel("Capso")
        icon.widthAnchor.constraint(equalToConstant: 52).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 52).isActive = true

        let deny = NSButton(title: String(localized: "Deny", bundle: bundle), target: self, action: #selector(reject))
        let session = NSButton(title: String(localized: "Only This Session", bundle: bundle), target: self, action: #selector(once))
        var choices = [deny, session]
        if identity.persistentSigner != nil {
            choices.append(NSButton(title: String(localized: "Allow", bundle: bundle), target: self, action: #selector(allow)))
        }
        let buttons = NSStackView(views: choices)
        buttons.spacing = 8
        buttons.distribution = .fillEqually
        let width = max(336, buttons.fittingSize.width)
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true

        func label(_ text: String, font: NSFont, color: NSColor = .labelColor) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = font
            field.textColor = color
            field.preferredMaxLayoutWidth = width
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            return field
        }
        let heading = label(title, font: .boldSystemFont(ofSize: 15))
        let details = label(String(localized: "It can read new screenshots and annotations, list windows open on the current desktop and capture them. Content is sent to the agent’s service provider.", bundle: bundle),
                            font: .systemFont(ofSize: 13))
        let signer = label(signature, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        let note = label(String(localized: "Other programs on your Mac may also control this agent.", bundle: bundle),
                         font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
        let stack = NSStackView(views: [icon, heading, details, signer, note, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.setCustomSpacing(5, after: signer)
        stack.setCustomSpacing(16, after: note)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22)
        install(stack, choices: choices, deny: deny)
    }

    private func install(_ stack: NSStackView, choices: [NSButton], deny: NSButton) {
        deny.keyEquivalent = "\r"
        contentView = stack
        setContentSize(stack.fittingSize)
        // This programmatic panel has no automatic key-view loop.
        for (index, button) in choices.enumerated() {
            button.nextKeyView = choices[(index + 1) % choices.count]
        }
        defaultButtonCell = deny.cell as? NSButtonCell
        initialFirstResponder = deny
    }

    func ask() async -> ApprovalChoice {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .deny); return }
                answer = continuation
                if styleMask.contains(.nonactivatingPanel) {
                    // Stay out of the key-window chain while the user is working.
                    AgentUploadProgress.position(self)
                    orderFront(nil)
                } else {
                    center()
                    NSApp.activate(ignoringOtherApps: true)
                    makeKeyAndOrderFront(nil)
                }
            }
        } onCancel: {
            Task { @MainActor in self.resolve(.deny) }
        }
    }

    @objc private func allow() { resolve(.allow) }
    @objc private func once() { resolve(.session) }
    @objc private func reject() { resolve(.deny) }
    override func cancelOperation(_ sender: Any?) {
        if compact != nil { shrink() } else { resolve(.deny) }
    }

    func windowWillClose(_ notification: Notification) {
        let pending = answer
        answer = nil
        pending?.resume(returning: .deny)
    }

    private func resolve(_ choice: ApprovalChoice) {
        guard let answer else { return }
        self.answer = nil
        playback = nil
        player?.pause()
        delegate = nil
        if isVisible { close() }
        answer.resume(returning: choice)
    }
}
