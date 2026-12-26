import Foundation
import Synchronization
import Testing
@testable import AgentKit

private func target(pid: Int32 = 42, bundle: String = "test.editor", app: String = "Editor",
                    title: String = "Project", visible: Bool = true, width: Double = 500) -> AgentWindow {
    AgentWindow(id: 7, pid: pid, bundleID: bundle, app: app, title: title,
                size: CGSize(width: width, height: 400), onScreen: visible)
}

@MainActor
private final class Recorder {
    let clock = Mutex(ContinuousClock.now)
    let connected = Mutex(true)
    let hide = Mutex(true)
    let frames = Mutex<[Double]>([])
    let failOCR = Mutex(false)
    let entry = UUID()
    var countdown = false
    var next: RecordingWindow? = RecordingWindow(target(), display: 1, hidden: false)
    var prompts: [RecordingConsent] = []
    var approved = 0
    var choice: ApprovalChoice = .session
    var simulateTimeout = false
    var stops: [RecordingEnd] = []
    var disconnectedOnStart = false
    var saveFails = false
    var noPicture = false
    var started = 0
    var stop: (() -> Void)?
    var mark: RecordingMark?
    lazy var source = WindowSource(bundleID: "test.host", permitted: { true }, busy: { self.countdown },
                                   executablePath: { _ in "/Applications/Editor" },
                                   credentialProvider: { _ in false }, windows: { [target()] },
                                   capture: { _, _, _, _ in throw AgentFailure.captureFailed })
    lazy var approvals = ApprovalCenter(store: MemoryApprovals(), now: { self.clock.withLock { $0 } },
                                         recordingPrompt: { consent in
        self.prompts.append(consent)
        if self.simulateTimeout { self.advance(45) }
        return self.choice
    }, prompt: { _, _ in self.approved += 1; return .session })
    lazy var tools = RecordingTools(now: { self.clock.withLock { $0 } }, inspect: { _ in self.next },
                                   start: { _, stop, end in
        self.started += 1
        self.stop = stop
        if self.disconnectedOnStart { self.connected.withLock { $0 = false } }
        return RecordingHandle(pixels: CGSize(width: 1000, height: 800), noPicture: { self.noPicture },
                               mark: { _, _, kind in self.mark = kind; return 0.5 }, stop: {
            end(.agent) { reason, _ in
                self.stops.append(reason)
                if reason == .discarded || reason == .historyOff { return nil }
                if self.saveFails { throw RecordingFailure.save }
                return SavedRecording(id: self.entry, duration: 3) { time in
                    self.frames.withLock { $0.append(time) }
                    return try? png()
                }
            }
        })
    })

    func advance(_ seconds: Int) { clock.withLock { $0 = $0.advanced(by: .seconds(seconds)) } }

    func client(enabled: Bool = true) async throws -> AgentSession {
        let captures = CaptureTools(source: CaptureSource(policy: {
            CapturePolicy(enabledSince: start, hideCredentials: self.hide.withLock { $0 })
        }, candidates: { [] }, read: { _ in throw AgentFailure.notFound }, recognize: { _ in
            if self.failOCR.withLock({ $0 }) { throw AgentFailure.recognition }
            return [RecognizedLine(text: "api_key=" + "valueForTesting", bounds: CGRect(x: 20, y: 10, width: 20, height: 10))]
        }))
        let client = AgentSession(identity: signed, isCurrent: { self.connected.withLock { $0 } },
                                  approvals: approvals, tools: captures, version: "1", windows: source,
                                  recordings: enabled ? tools : nil)
        let hello = try await client.response(handshake())
        #expect(hello?["result"]?["instructions"]?.string?.contains("recording") == false)
        _ = try await client.response(ready)
        return client
    }

    func poll() async { await tools.checkWindow(source, target: target(), display: 1) }
}

private extension AgentSession {
    func tool(_ name: String = "start_recording", _ arguments: JSON = ["window_id": 7]) async throws -> JSON {
        let request: JSON = ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                             "params": ["name": .string(name), "arguments": arguments]]
        let reply = try await response(request)
        return try #require(reply?["result"] ?? reply?["error"])
    }

    func finish(discard: Bool = false) async throws -> JSON {
        try await tool("finish_recording", ["discard": .bool(discard)])
    }

    func listed() async throws -> [JSON] {
        let reply = try await response(["jsonrpc": "2.0", "id": 3, "method": "tools/list"])
        guard case .array(let entries) = reply?["result"]?["tools"] else { throw AgentFailure.unavailable }
        return entries
    }
}

private func refused(_ result: JSON, _ failure: RecordingFailure) throws {
    #expect(result["isError"] == true)
    #expect(try output(result) == [.text(failure.rawValue)])
}

@MainActor
@Suite struct RecordingTests {
    @Test func hiddenByDefaultAndAlwaysInRelease() async throws {
        let recorder = Recorder()
        #if DEBUG
        let client = try await recorder.client(enabled: false)
        #else
        let client = try await recorder.client()
        #endif
        let names = try await client.listed().compactMap { $0["name"]?.string }
        #expect(names == ["list_captures", "read_capture", "get_capture_image", "list_windows", "capture_window"])
        for name in ["start_recording", "mark_click", "finish_recording"] {
            let error = try await client.tool(name)
            #expect(error["code"] == -32602)
            #expect(error["message"] == "Unknown tool name. See tools/list.")
        }
        #expect(recorder.approved == 0)
    }

    @Test func frameSelection() {
        let times = RecordingTools.times(marks: [1, 2, 3, 4, 5, 6, 7], duration: 10)
        #expect(times.count == 6)
        #expect(Array(times.prefix(5)) == [0, 1.95, 3.95, 4.95, 6.95])
        let endpoints = RecordingTools.times(marks: [], duration: 4)
        #expect(RecordingTools.times(marks: [1], duration: 4) == endpoints)
        let close = RecordingTools.times(marks: [0, 0.01, 1, 1.02], duration: 4)
        #expect(close == [0, 0.95, 1, endpoints.last!])
        #expect(times.last! < 10)
    }

    #if DEBUG
    @Test func schemaAndValidationBeforeConsent() async throws {
        let r = Recorder()
        let client = try await r.client()
        let list = try await client.listed()
        #expect(list.count == 8)
        for tool in list.suffix(3) { #expect(tool["annotations"]?["readOnlyHint"] == false) }
        let invalid: [JSON] = [[:], ["app": "X", "window_id": 1], ["window_id": -1], ["app": " "],
                               ["app": "X", "max_seconds": 0], ["app": "X", "max_seconds": 301],
                               ["app": "X", "purpose": 42], ["app": "X", "include_image": true]]
        for args in invalid { #expect(try await client.tool("start_recording", args)["code"] == -32602) }
        let marks: [JSON] = [[:], ["x": -1, "y": 0], ["x": 0, "y": 2], ["x": 1, "y": 1, "kind": "key"],
                             ["x": 0, "y": 0, "text": "ignored"]]
        for args in marks { #expect(try await client.tool("mark_click", args)["code"] == -32602) }
        #expect(try await client.tool("finish_recording", ["discard": 1])["code"] == -32602)
        #expect(try await client.tool("finish_recording", ["recording_id": "bad"])["code"] == -32602)
        r.countdown = true
        #expect(try output(await client.tool()) == [.text(AgentFailure.captureBusy.message)])
        #expect(r.approved == 0 && r.prompts.isEmpty)
    }

    @Test func startMarkFinishAndPrivacySwitch() async throws {
        let r = Recorder()
        let client = try await r.client()
        let purpose = "\n\u{202E}demo" + String(repeating: "a", count: 200)
        let metadata = try body(await client.tool("start_recording", ["app": "editor", "purpose": .string(purpose)]))
        #expect(metadata["window_points"]?["width"] == 500)
        #expect(metadata["video_pixels"]?["height"] == 800)
        #expect(metadata["max_seconds"] == 120)
        #expect(r.prompts.first?.purpose == "demo" + String(repeating: "a", count: 124))
        let mark = try body(await client.tool("mark_click", ["x": 1, "y": 0, "kind": "type"]))
        #expect(mark["seconds"] == .number(0.5) && r.mark == .type)
        r.hide.withLock { $0 = false }
        let first = try await client.finish()
        #expect(try body(first)["history_id"] == .string(r.entry.uuidString))
        #expect(try body(first)["video"] == ["status": "unsupported"])
        #expect(try output(first).count == 3)
        #expect(try await client.finish() == first)
        #expect(r.frames.withLock { $0.count } == 4)
        r.hide.withLock { $0 = true }
        let masked = try await client.finish()
        #expect(try output(masked)[1] != output(first)[1])
        #expect(try await client.finish() == masked)
        #expect(r.frames.withLock { $0.count } == 6)
        try refused(await client.finish(discard: true), .saved)
        r.advance(600)
        try refused(await client.finish(), .expired)
        #expect(r.stops == [.agent])
    }

    @Test func failedRecognitionNeverSendsOriginalAndRevocationDropsResult() async throws {
        let r = Recorder()
        r.failOCR.withLock { $0 = true }
        let client = try await r.client()
        _ = try await client.tool()
        let result = try await client.finish()
        #expect(try output(result).count == 1)
        #expect(try body(result)["frame_seconds"] == [])
        r.tools.revoke(entry: r.entry)
        try refused(await client.finish(), .expired)
    }

    @Test func cooldownIsPerConnectionAndClearsAfterApproval() async throws {
        let r = Recorder()
        let client = try await r.client()
        r.choice = .deny
        r.simulateTimeout = true
        #expect(try output(await client.tool()) == [.text(AgentFailure.timeout.message)])
        r.simulateTimeout = false
        r.advance(59)
        try refused(await client.tool(), .cooldown)
        r.advance(1)
        try refused(await client.tool(), .declined)
        try refused(await client.tool(), .cooldown)
        #expect(try await client.response(listing)?["result"]?["isError"] == false)
        r.advance(60)
        r.choice = .session
        _ = try await client.tool()
        _ = try await client.finish(discard: true)
        r.choice = .deny
        try refused(await client.tool(), .declined)
        r.advance(60)
        try refused(await client.tool(), .denied)
        r.advance(120)
        try refused(await client.tool(), .denied)
        #expect(r.prompts.count == 5)
        let other = try await r.client()
        try refused(await other.tool(), .declined)
    }

    @Test func simultaneousClientsAndUserStop() async throws {
        let r = Recorder()
        let one = try await r.client()
        let two = try await r.client()
        async let a = one.tool()
        async let b = two.tool()
        let (x, y) = try await (a, b)
        let (winner, other) = x["isError"] == true ? (two, one) : (one, two)
        #expect(x["isError"] != y["isError"])
        #expect(r.started == 1 && r.prompts.count == 1)
        try refused(await other.finish(), .inactive)
        r.stop?()
        try refused(await winner.finish(discard: true), .saved)
        #expect(try body(await winner.finish())["reason"] == "user")
        #expect(r.stops == [.user])
    }

    @Test func disconnectAndSettingsStopAndKeepRecording() async throws {
        for reason in [RecordingEnd.historyOff, .disabled, .quit, .disconnected, .user] {
            let r = Recorder()
            let client = try await r.client()
            _ = try await client.tool()
            if reason == .disconnected { await client.close() }
            await r.tools.stopAndWait(reason)
            #expect(r.stops == [reason])
            if reason == .historyOff { try refused(await client.finish(), .historyOff) }
        }
    }

    @Test func disconnectedWhileStarting() async throws {
        let r = Recorder()
        r.disconnectedOnStart = true
        let client = try await r.client()
        #expect(try await client.tool()["isError"] == true)
        await r.tools.stopAndWait(.quit)
        #expect(r.stops == [.disconnected])
    }

    @Test func recheckBeforeStartAndWhileRecording() async throws {
        let r = Recorder()
        let client = try await r.client()
        r.next = RecordingWindow(target(title: "Other"), display: 1, hidden: false)
        #expect(try output(await client.tool()) == [.text(AgentFailure.windowChanged.message)])
        #expect(r.started == 0)
        for replacement in [target(pid: 444), target(bundle: "test.other"), target(app: "Authentication")] {
            r.next = RecordingWindow(target(), display: 1, hidden: false)
            _ = try await client.tool()
            r.next = RecordingWindow(replacement, display: 1, hidden: false)
            await r.poll()
            #expect(try body(await client.finish())["reason"] == "window_changed")
        }
    }

    @Test func windowDisappearsBeforeDriverPoll() async throws {
        let r = Recorder()
        let client = try await r.client()
        _ = try await client.tool()
        r.next = nil
        await r.poll()
        #expect(try body(await client.finish())["reason"] == "window_closed")
    }

    @Test func suspendedStreamWithoutFurtherFrames() async throws {
        let r = Recorder()
        let client = try await r.client()
        _ = try await client.tool()
        r.next = RecordingWindow(target(visible: false), display: 1, hidden: false)
        r.noPicture = true
        await r.poll()
        r.advance(5)
        await r.poll()
        #expect(try body(await client.finish())["reason"] == "no_picture")
    }

    @Test func staticOrOffscreenDoesNotMeanMissingPicture() async throws {
        let r = Recorder()
        let client = try await r.client()
        _ = try await client.tool()
        r.next = RecordingWindow(target(visible: false, width: 600), display: 2, hidden: false)
        await r.poll()
        r.advance(20)
        await r.poll()
        r.noPicture = true
        await r.poll()
        r.advance(4)
        await r.poll()
        #expect(r.stops.isEmpty)
        r.noPicture = false
        await r.poll()
        r.next = RecordingWindow(target(), display: 1, hidden: true)
        await r.poll()
        r.advance(5)
        await r.poll()
        let result = try body(await client.finish())
        #expect(result["reason"] == "no_picture")
        #expect(result["moved_display"] == true && result["resized"] == true)
    }

    @Test func discardAndMarkLimit() async throws {
        let r = Recorder()
        let client = try await r.client()
        _ = try await client.tool()
        for _ in 0..<10 { #expect(try await client.tool("mark_click", ["x": 0, "y": 1])["isError"] == false) }
        try refused(await client.tool("mark_click", ["x": 0, "y": 1]), .rate)
        r.advance(1)
        #expect(try await client.tool("mark_click", ["x": 0, "y": 1])["isError"] == false)
        #expect(try body(await client.finish(discard: true)) == ["reason": "discarded"])
        #expect(r.stops == [.discarded] && r.frames.withLock { $0.isEmpty })
    }

    @Test func automaticStopPreservesReceiptUntilDeleted() async throws {
        let r = Recorder()
        let client = try await r.client()
        let startResult = try body(await client.tool("start_recording", ["window_id": 7, "max_seconds": 1]))
        let id = try #require(startResult["recording_id"])
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while r.stops.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(r.stops == [.timeLimit])
        let result = try await client.tool("finish_recording", ["recording_id": id])
        #expect(try body(result)["reason"] == "time_limit")
        let other = try await r.client()
        try refused(await other.tool("finish_recording", ["recording_id": id]), .expired)
        r.tools.revoke()
        try refused(await client.finish(), .expired)
    }

    @Test func markCeilingAppliesAcrossRateWindows() async throws {
        let r = Recorder()
        let client = try await r.client()
        _ = try await client.tool()
        for index in 0..<2000 {
            if index % 10 == 0 { r.advance(1) }
            let result = try await client.tool("mark_click", ["x": 1, "y": 0, "kind": "right_click"])
            try #require(result["isError"] == false)
        }
        #expect(r.mark == .rightClick)
        r.advance(1)
        try refused(await client.tool("mark_click", ["x": 0, "y": 1]), .marks)
        let result = try await client.finish()
        #expect(try body(result)["marks"] == 2000)
    }

    @Test func historyFailureWithholdsAllContent() async throws {
        let r = Recorder()
        r.saveFails = true
        let client = try await r.client()
        _ = try await client.tool()
        try refused(await client.finish(), .save)
        try refused(await client.finish(), .save)
        #expect(r.frames.withLock { $0.isEmpty })
    }
    #endif
}
