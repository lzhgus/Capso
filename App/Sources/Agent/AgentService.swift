import AgentKit
import AppKit
import CaptureKit
import HistoryKit
import SharedKit

@MainActor
final class AgentService {
    let approvals: ApprovalCenter
    let runtime: AgentRuntime
    let history: HistoryCoordinator
    static let approvalsChanged = Notification.Name("agentApprovalsChanged")
    private var observation: NSKeyValueObservation?

    init(history: HistoryCoordinator, bundleID: String, defaults: UserDefaults = .standard,
         support: URL? = nil, approvalStore: (any ApprovalStore)? = nil,
         busy: @escaping @MainActor @Sendable () -> Bool) {
        self.history = history
        let approvals = ApprovalCenter(
            store: approvalStore ?? KeychainApprovalStore(bundleID: bundleID),
            shouldDefer: { busy() || NSApp.modalWindow != nil },
            didChange: {
                Task { @MainActor in NotificationCenter.default.post(name: Self.approvalsChanged, object: nil) }
            }
        ) { name, identity in
            await ConsentPanel(name: name, identity: identity).ask()
        }
        self.approvals = approvals
        runtime = AgentRuntime {
            let endpoint = try AgentEndpoint(bundleID: bundleID, support: support)
            let tools = CaptureTools(source: Self.source(history: history, defaults: defaults))
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
            return try AgentListener(endpoint: endpoint, approvals: approvals, tools: tools, version: version,
                                     windows: Self.windowSource(history: history, bundleID: bundleID, busy: busy))
        }
        observation = defaults.observe(\.agentHistoryStart, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.runtime.update(enabled: history.settings.aiAgentsEnabled) }
        }
        runtime.update(enabled: history.settings.aiAgentsEnabled)
    }

    func setEnabled(_ enabled: Bool) {
        history.settings.aiAgentsEnabled = enabled
        runtime.update(enabled: history.settings.aiAgentsEnabled)
    }

    func stop() {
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
            return AuthorizedImage(bytes: data, annotations: capture.annotations)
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

private extension AgentWindow {
    init(_ info: WindowInfo) {
        self.init(id: info.id, pid: info.ownerPID, bundleID: info.appBundleIdentifier, app: info.appName,
                  title: info.title, size: info.frame.size, onScreen: info.isOnScreen)
    }
}

private extension UserDefaults {
    @objc dynamic var agentHistoryStart: Date? { object(forKey: "agentHistoryStart") as? Date }
}

@MainActor
private final class ConsentPanel: NSPanel, NSWindowDelegate {
    private var answer: CheckedContinuation<ApprovalChoice, Never>?

    init(name: String, identity: AgentIdentity) {
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        delegate = self
        let signer = identity.signer.map { "\($0.team) / \($0.identifier)" } ?? String(localized: "No verified signer")
        let canRemember = identity.persistentSigner != nil
        let title = String(localized: "Allow this agent to read screenshots and capture windows?")
        let message = String(localized: "Reported client name: \(name)\nDirect parent: \(ApprovalCenter.cleanLabel(identity.executable))\nSigner: \(ApprovalCenter.cleanLabel(signer))\n\nThis agent can list and capture visible windows. App names, window titles, screenshots and recognized text will be sent to its service provider. Other programs on your Mac may also control this agent.")

        let heading = NSTextField(wrappingLabelWithString: title)
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let details = NSTextField(wrappingLabelWithString: message)
        let deny = NSButton(title: String(localized: "Deny"), target: self, action: #selector(reject))
        let session = NSButton(title: String(localized: "Only This Session"), target: self, action: #selector(once))
        let buttons = NSStackView(views: [deny, session])
        if canRemember {
            buttons.addArrangedSubview(NSButton(title: String(localized: "Allow"), target: self, action: #selector(allow)))
        }
        deny.keyEquivalent = "\r"

        let stack = NSStackView(views: [heading, details, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        let width = max(390, buttons.fittingSize.width)
        for label in [heading, details] {
            label.preferredMaxLayoutWidth = width
            label.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        contentView = stack
        setContentSize(stack.fittingSize)
        defaultButtonCell = deny.cell as? NSButtonCell
        initialFirstResponder = deny
    }

    func ask() async -> ApprovalChoice {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .deny); return }
                answer = continuation
                center()
                NSApp.activate(ignoringOtherApps: true)
                makeKeyAndOrderFront(nil)
            }
        } onCancel: {
            Task { @MainActor in self.resolve(.deny) }
        }
    }

    @objc private func allow() { resolve(.allow) }
    @objc private func once() { resolve(.session) }
    @objc private func reject() { resolve(.deny) }
    override func cancelOperation(_ sender: Any?) { resolve(.deny) }

    func windowWillClose(_ notification: Notification) {
        let pending = answer
        answer = nil
        pending?.resume(returning: .deny)
    }

    private func resolve(_ choice: ApprovalChoice) {
        guard let answer else { return }
        self.answer = nil
        delegate = nil
        if isVisible { close() }
        answer.resume(returning: choice)
    }
}
