import AgentKit
import AppKit
import HistoryKit
import SharedKit

@MainActor
final class AgentService {
    let approvals: ApprovalCenter
    private let listener: AgentListener
    private var observation: NSKeyValueObservation?

    init(history: HistoryCoordinator, bundleID: String,
         selecting: @escaping @MainActor @Sendable () -> Bool) throws {
        let endpoint = try AgentEndpoint(bundleID: bundleID)
        let approvals = ApprovalCenter(store: KeychainApprovalStore(bundleID: bundleID),
                                       shouldDefer: { selecting() || NSApp.modalWindow != nil }) { name, identity in
            await ConsentPanel(name: name, identity: identity).ask()
        }
        self.approvals = approvals
        let tools = CaptureTools(source: Self.source(history: history))
        listener = try AgentListener(endpoint: endpoint, approvals: approvals, tools: tools,
                                     version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1")
        observation = UserDefaults.standard.observe(\.agentHistoryStart, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                if !history.settings.aiAgentsEnabled { self?.stop() }
            }
        }
    }

    func stop() {
        observation?.invalidate()
        listener.stop()
    }

    static func source(history: HistoryCoordinator, defaults: UserDefaults = .standard) -> CaptureSource {
        CaptureSource(policy: { @MainActor in
            guard let start = history.settings.agentHistoryStart else { throw AgentFailure.disabled }
            guard history.settings.historyEnabled else { throw AgentFailure.historyDisabled }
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

    /// The bridge never enters the application lifecycle or owns capture permissions.
    static func runBridge() -> Never {
        guard AppSettings().aiAgentsEnabled, let id = Bundle.main.bundleIdentifier,
              let endpoint = try? AgentEndpoint(bundleID: id) else { exit(1) }
        let url = Bundle.main.bundleURL
        DispatchQueue.global(qos: .userInitiated).async {
            let bridge = AgentBridge(endpoint: endpoint) {
                DispatchQueue.main.async {
                    let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                    guard !running.contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) else { return }
                    let options = NSWorkspace.OpenConfiguration()
                    options.activates = false
                    NSWorkspace.shared.openApplication(at: url, configuration: options) { _, _ in }
                }
            }
            do {
                try bridge.run()
                exit(0)
            } catch {
                exit(1)
            }
        }
        dispatchMain()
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
        func label(_ value: String) -> String {
            String(value.unicodeScalars.filter {
                !$0.properties.isBidiControl && !CharacterSet.controlCharacters.contains($0)
                    && !CharacterSet.newlines.contains($0)
            })
        }
        let title = String(localized: "Allow this agent to read screenshots?")
        let message = String(localized: "Reported client name: \(label(name))\nDirect parent: \(label(identity.executable))\nSigner: \(label(signer))\n\nScreenshots and recognized text will be sent to the agent’s service provider. Other programs on your Mac may also control this agent.")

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
