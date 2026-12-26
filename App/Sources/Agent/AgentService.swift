import AgentKit
import AppKit
import HistoryKit
import SharedKit

@MainActor
final class AgentService {
    let approvals: ApprovalCenter
    private let listener: AgentListener
    private var observation: NSKeyValueObservation?

    init(history: HistoryCoordinator, bundleID: String) throws {
        let endpoint = try AgentEndpoint(bundleID: bundleID)
        let approvals = ApprovalCenter(store: KeychainApprovalStore(bundleID: bundleID),
                                       prompt: Self.requestConsent)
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
            try await OCRProcessFallback.recognize(image: image, detectURLs: false).map {
                RecognizedLine(text: $0.text, bounds: $0.boundingBox)
            }
        })
    }

    private static func requestConsent(_ name: String, _ identity: AgentIdentity) async -> ApprovalChoice {
        while NSApp.modalWindow != nil {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return .deny }
        }
        guard !Task.isCancelled else { return .deny }
        let alert = NSAlert()
        let signer = identity.signer.map { "\($0.team) / \($0.identifier)" } ?? String(localized: "No verified signer")
        let canRemember = identity.persistentSigner != nil
        func label(_ value: String) -> String {
            String(value.unicodeScalars.filter {
                !$0.properties.isBidiControl && !CharacterSet.controlCharacters.contains($0)
                    && !CharacterSet.newlines.contains($0)
            })
        }
        alert.messageText = String(localized: "Allow this agent to read screenshots?")
        alert.informativeText = String(localized: "Reported client name: \(label(name))\nDirect parent: \(label(identity.executable))\nSigner: \(label(signer))\n\nScreenshots and recognized text will be sent to the agent’s service provider. Other programs on your Mac may also control this agent.")
        if canRemember { alert.addButton(withTitle: String(localized: "Allow")) }
        alert.addButton(withTitle: String(localized: "Only This Session"))
        let deny = alert.addButton(withTitle: String(localized: "Deny"))
        deny.keyEquivalent = "\u{1b}"
        alert.window.defaultButtonCell = deny.cell as? NSButtonCell
        NSApp.activate(ignoringOtherApps: true)
        return await withTaskCancellationHandler {
            let result = alert.runModal()
            if result == .alertFirstButtonReturn { return canRemember ? .allow : .session }
            if canRemember && result == .alertSecondButtonReturn { return .session }
            return .deny
        } onCancel: {
            RunLoop.main.perform(inModes: [.modalPanel]) {
                MainActor.assumeIsolated {
                    if NSApp.modalWindow === alert.window { NSApp.abortModal() }
                }
            }
        }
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
