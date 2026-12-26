import Darwin
import Foundation
import OCRKit
import SharedKit

@MainActor
final class OCRPrewarmer {
    static let shared = OCRPrewarmer(settings: AppSettings())

    private enum Phase { case idle, helper, local }

    private let settings: AppSettings
    private let systemBuild: String
    private let now: () -> ContinuousClock.Instant
    private let helper: @MainActor () async -> Bool
    private let otherScriptsHelper: @MainActor () async -> Void
    private let prewarm: @MainActor () async -> Bool
    private let agentPrewarm: @MainActor () async -> Bool
    private var pendingAgentWarmup = false
    private var lastAgentSuccess: ContinuousClock.Instant?
    private let sleep: @MainActor (Duration) async throws -> Void
    private var phase = Phase.idle
    private var launchScheduled = false
    private var helperFailures = 0
    private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var lastSuccess: ContinuousClock.Instant?

    init(
        settings: AppSettings,
        systemBuild: String = OCRPrewarmer.currentSystemBuild(),
        now: @escaping () -> ContinuousClock.Instant = { .now },
        helper: @escaping @MainActor () async -> Bool = { await OCRProcessFallback.prewarmInFreshProcess() },
        otherScriptsHelper: @escaping @MainActor () async -> Void = {
            await OCRProcessFallback.prewarmOtherScriptsInFreshProcess()
        },
        prewarm: @escaping @MainActor () async -> Bool = { await TextRecognizer.prewarm() },
        agentPrewarm: @escaping @MainActor () async -> Bool = {
            await TextRecognizer.prewarm(usesLanguageCorrection: false)
        },
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.settings = settings
        self.systemBuild = systemBuild
        self.now = now
        self.helper = helper
        self.otherScriptsHelper = otherScriptsHelper
        self.prewarm = prewarm
        self.agentPrewarm = agentPrewarm
        self.sleep = sleep
    }

    @discardableResult
    func prewarmAtLaunch() -> Task<Void, Never>? {
        let agents = settings.aiAgentsEnabled
        if settings.ocrPrewarmSystemBuild == systemBuild {
            return agents ? prewarmForInteraction(forAgents: true) : nil
        }
        guard !launchScheduled, phase == .idle,
              agents || settings.ocrOnboardingShown || settings.translationOnboardingShown else { return nil }
        pendingAgentWarmup = agents
        launchScheduled = true
        phase = .helper
        return Task(priority: .utility) {
            defer { launchScheduled = false }
            while true {
                if await runHelper() {
                    await warmAgentIfNeeded()
                    return
                }
                guard canRunHelper else { return }
                do {
                    try await sleep(.seconds(60))
                } catch {
                    return
                }
                guard phase == .idle, canRunHelper, settings.ocrPrewarmSystemBuild != systemBuild else { return }
                phase = .helper
            }
        }
    }

    @discardableResult
    func prewarmForInteraction(forAgents: Bool = false) -> Task<Void, Never>? {
        let last = forAgents ? lastAgentSuccess : lastSuccess
        if let last, now() - last < .seconds(60) { return nil }
        // An ordinary OCR request may already be warming up when the switch changes.
        if forAgents { pendingAgentWarmup = true }
        guard phase == .idle else { return nil }

        let isCold = settings.ocrPrewarmSystemBuild != systemBuild
        guard !isCold || canRunHelper else { return nil }
        phase = isCold ? .helper : .local
        return Task(priority: .utility) {
            if phase == .helper {
                guard await runHelper() else { return }
                phase = .local
            }
            if !forAgents, await prewarm() { lastSuccess = now() }
            await warmAgentIfNeeded()
            phase = .idle
        }
    }

    private func warmAgentIfNeeded() async {
        guard pendingAgentWarmup else { return }
        phase = .local
        defer {
            pendingAgentWarmup = false
            phase = .idle
        }
        if settings.aiAgentsEnabled, await agentPrewarm() { lastAgentSuccess = now() }
    }

    func waitForHelper() async throws {
        guard phase == .helper else { return }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        waiters[id] = continuation
        defer { waiters[id] = nil }
        for await _ in stream {}
        try Task.checkCancellation()
    }

    /// Every accurate request waits for a running helper, so stop starting one that keeps failing.
    private var canRunHelper: Bool { helperFailures < 3 }

    private func runHelper() async -> Bool {
        // A cold Vision failure can poison accurate recognition for the process lifetime.
        let success = await helper()
        if success { settings.ocrPrewarmSystemBuild = systemBuild } else { helperFailures += 1 }
        phase = .idle
        for waiter in waiters.values { waiter.finish() }
        waiters.removeAll()
        // Rarely needed, so nothing waits for these.
        if success { Task(priority: .utility) { await otherScriptsHelper() } }
        return success
    }

    private static func currentSystemBuild() -> String {
        var buffer = [UInt8](repeating: 0, count: 256)
        var size = buffer.count
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else {
            return ProcessInfo.processInfo.operatingSystemVersionString
        }
        return String(decoding: buffer.prefix(size).dropLast(), as: UTF8.self)
    }
}
