import CoreGraphics
import Foundation
import Synchronization
import SharedKit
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
    let protectedOwner = Mutex(false)
    let screenPermission = Mutex(true)
    let entry = UUID()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var exports: URL { directory.appendingPathComponent("exports") }
    let calls = Mutex(0)
    let secretAt = Mutex<Int?>(nil)
    let ocrCount = Mutex(0)
    let frameTime = Mutex<@Sendable (Double) -> Double>({ $0 })

    nonisolated static func testImage(_ time: Double) -> CGImage? {
        let context = CGContext(data: nil, width: 100, height: 50, bitsPerComponent: 8, bytesPerRow: 400,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.setFillColor(gray: 1, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: 100, height: 50))
        context?.setFillColor(gray: 0, alpha: 1)
        if time > 0 { context?.fill(CGRect(x: Int(time * 5) % 100, y: 1, width: 1, height: 1)) }
        return context?.makeImage()
    }

    var duration = 3.0
    var wait: Duration = .seconds(2)
    var render: SavedRecording.Export = { url, progress in
        progress(1)
        try Data([42]).write(to: url)
    }
    var canExport = true
    var delaySave = false
    var holdStop = false
    var endReason = RecordingEnd.agent
    var completion: RecordingTools.Completion?

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
    var foreground = false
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
    lazy var source = WindowSource(bundleID: "test.host", permitted: { self.screenPermission.withLock { $0 } }, busy: { self.countdown },
                                   executablePath: { _ in "/Applications/Editor" },
                                   credentialProvider: { _ in self.protectedOwner.withLock { $0 } }, windows: { [target()] },
                                   capture: { _, _, _, _ in throw AgentFailure.captureFailed })
    var uploads: UploadSpy?
    lazy var approvals = ApprovalCenter(store: MemoryApprovals(), now: { self.clock.withLock { $0 } },
                                         uploadPrompt: { await self.uploads?.ask($0) ?? .deny },
                                         recordingPrompt: { consent in
        self.prompts.append(consent)
        if self.simulateTimeout { self.advance(45) }
        return self.choice
    }, prompt: { _, _ in self.approved += 1; return .session })
    lazy var tools = makeTools()

    private func makeTools() -> RecordingTools {
        RecordingTools(now: { self.clock.withLock { $0 } }, exportDirectory: exports, responseLimit: wait,
                                   foregroundBusy: { self.foreground }, inspect: { _, _ in self.next },
                                   start: { _, stop, end in
        self.started += 1
        self.stop = stop
        self.completion = end
        if self.disconnectedOnStart { self.connected.withLock { $0 = false } }
        return RecordingHandle(pixels: CGSize(width: 1000, height: 800), noPicture: { self.noPicture },
                               mark: { _, _, kind in self.mark = kind; return 0.5 }, stop: {
            if self.holdStop { return }
            end(self.endReason) { reason, _ in
                self.stops.append(reason)
                if self.delaySave { try await Task.sleep(for: .milliseconds(300)) }
                if reason == .discarded || reason == .historyOff { return nil }
                if self.saveFails { throw RecordingFailure.save }
                let export = self.render
                return SavedRecording(id: self.entry, duration: self.duration,
                                      canExport: { self.canExport }, export: { url, progress in
                    self.calls.withLock { $0 += 1 }
                    try await export(url, progress)
                }) { time in
                    self.frames.withLock { $0.append(time) }
                    return Self.testImage(self.frameTime.withLock { $0(time) })
                }
            }
        })
        })
    }

    func advance(_ seconds: Int) { clock.withLock { $0 = $0.advanced(by: .seconds(seconds)) } }

    func client(enabled: Bool = true) async throws -> AgentSession {
        let captures = CaptureTools(source: CaptureSource(policy: {
            CapturePolicy(enabledSince: start, hideCredentials: self.hide.withLock { $0 })
        }, candidates: { [] }, read: { _ in throw AgentFailure.notFound }, recognizeFrame: { _ in
            let index = self.ocrCount.withLock { count in count += 1; return count }
            if self.failOCR.withLock({ $0 }) { throw AgentFailure.recognition }
            guard self.secretAt.withLock({ $0 }) == index else { return [] }
            return [RecognizedLine(text: "api_key=" + "valueForTesting", bounds: CGRect(x: 20, y: 10, width: 20, height: 10))]
        }, recognize: { _ in
            Issue.record("Recording frames must not reach the screenshot retry path")
            throw AgentFailure.recognition
        }))
        let client = AgentSession(identity: signed, isCurrent: { self.connected.withLock { $0 } },
                                  approvals: approvals, tools: captures, version: "1", windows: source,
                                  recordings: enabled ? tools : nil, uploads: uploads?.host)
        let hello = try await client.response(handshake())
        let instructions = try #require(hello?["result"]?["instructions"]?.string)
        for tool in ["start_recording", "mark_click", "finish_recording"] {
            #expect(instructions.contains(tool) == enabled)
        }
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
    @Test func hiddenWithoutRecordingHost() async throws {
        let recorder = Recorder()
        let client = try await recorder.client(enabled: false)
        let names = try await client.listed().compactMap { $0["name"]?.string }
        #expect(names == ["list_captures", "read_capture", "get_capture_image", "list_windows", "capture_window"])
        for name in ["start_recording", "mark_click", "finish_recording"] {
            let error = try await client.tool(name)
            #expect(error["code"] == -32602)
            #expect(error["message"] == "Unknown tool name. See tools/list.")
        }
        #expect(recorder.approved == 0)
    }

    @Test func sampleTimesIncludeBothEndsAndStayWithinBudget() throws {
        #expect(FrameReview.samples(duration: 0.01) == [0])
        let short = FrameReview.samples(duration: 10)
        #expect(Array(short.dropLast()) == [0, 3, 6, 9])
        for length in [117.5, 120.0, 300] {
            let times = FrameReview.samples(duration: length)
            #expect(times.count == 40)
            #expect(times.first == 0)
            #expect(abs(try #require(times.last) - length) < 0.04)
            #expect(abs(times[20] - 20 * times[1]) < 0.0001)
        }
    }

    @Test func deliveryLeaseSurvivesRelaunchAndStartsAtRevocation() throws {
        let r = Recorder()
        defer { r.cleanup() }
        var date = Date(timeIntervalSince1970: 1_700_000_000)
        let files = RecordingExports(directory: r.exports, now: { date })
        let stage = try files.stage()
        try Data([42]).write(to: stage)
        let url = try files.publish(stage, id: r.entry)
        date.addTimeInterval(570)
        files.endAccess(r.entry)
        let unfinished = try files.stage()
        try Data([1]).write(to: unfinished)
        date.addTimeInterval(86_399)
        let afterRestart = RecordingExports(directory: r.exports, now: { date })
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: unfinished.path))
        date.addTimeInterval(2)
        afterRestart.sweep()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func cleanupOnlyRemovesOwnedFilesAndNeverFollowsLinkedDirectories() throws {
        let r = Recorder()
        defer { r.cleanup() }
        let fm = FileManager.default
        let files = RecordingExports(directory: r.exports)
        let stage = try files.stage()
        try Data().write(to: stage)
        #expect(throws: AgentFailure.storage) { try files.publish(stage, id: r.entry) }
        let unrelated = r.exports.appendingPathComponent("other.mp4")
        try Data([1]).write(to: unrelated)
        files.delete(nil)
        #expect(!fm.fileExists(atPath: stage.path))
        #expect(fm.fileExists(atPath: unrelated.path))
        let actual = r.directory.appendingPathComponent("unrelated")
        try fm.moveItem(at: r.exports, to: actual)
        let protected = actual.appendingPathComponent(r.entry.uuidString + ".mp4")
        try Data([2]).write(to: protected)
        try fm.createSymbolicLink(at: r.exports, withDestinationURL: actual)
        let restarted = RecordingExports(directory: r.exports)
        restarted.delete(nil)
        #expect(fm.fileExists(atPath: protected.path))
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

    @Test func schemaAndValidationBeforeConsent() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        let client = try await r.client()
        let list = try await client.listed()
        #expect(list.count == 8)
        #expect(list.suffix(3).compactMap { $0["name"]?.string } == ["start_recording", "mark_click", "finish_recording"])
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
        defer { r.cleanup() }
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
        #expect(try body(first)["video"]?["status"] == "ready")
        let path = try #require(try body(first)["video"]?["path"]?.string)
        #expect(URL(fileURLWithPath: path).lastPathComponent == r.entry.uuidString + ".mp4")
        #expect(r.ocrCount.withLock { $0 } == 0)
        r.secretAt.withLock { $0 = 1 }
        #expect(try output(first).count == 3)
        #expect(try await client.finish() == first)
        #expect(r.frames.withLock { $0.count } == 4)
        r.hide.withLock { $0 = true }
        let masked = try await client.finish()
        #expect(try body(masked)["video"]?["status"] == "withheld")
        #expect(try body(masked)["video"]?["path"] == nil)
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
        defer { r.cleanup() }
        r.failOCR.withLock { $0 = true }
        let client = try await r.client()
        _ = try await client.tool()
        let result = try await client.finish()
        #expect(try output(result).count == 1)
        #expect(try body(result)["frame_seconds"] == [])
        #expect(try body(result)["video"]?["status"] == "withheld")
        #expect(try body(result)["video"]?["path"] == nil)
        r.tools.revoke(entry: r.entry)
        try refused(await client.finish(), .expired)
    }

    @Test func cooldownIsPerConnectionAndClearsAfterApproval() async throws {
        let r = Recorder()
        defer { r.cleanup() }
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
        defer { r.cleanup() }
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
        defer { r.cleanup() }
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
        defer { r.cleanup() }
        r.disconnectedOnStart = true
        let client = try await r.client()
        #expect(try await client.tool()["isError"] == true)
        await r.tools.stopAndWait(.quit)
        #expect(r.stops == [.disconnected])
    }

    @Test func recheckBeforeStartAndWhileRecording() async throws {
        let r = Recorder()
        defer { r.cleanup() }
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

    @Test func permissionLossStopsTheSingleWindowMonitor() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        let client = try await r.client()
        _ = try await client.tool()
        r.screenPermission.withLock { $0 = false }
        await r.poll()
        #expect(try body(await client.finish())["reason"] == "window_changed")
    }

    @Test func signingCheckIsRepeatedForTheSameWindowAndOwner() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        let client = try await r.client()
        _ = try await client.tool()
        await r.poll()
        #expect(r.stops.isEmpty)
        r.protectedOwner.withLock { $0 = true }
        await r.poll()
        #expect(try body(await client.finish())["reason"] == "window_changed")
    }

    @Test func reusedWindowNumberAndRecycledPIDEndRecording() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        let client = try await r.client()
        for replacement in [target(pid: 444), target()] {
            r.next = RecordingWindow(target(), display: 1, hidden: false, launchDate: start)
            _ = try await client.tool()
            let newLaunch = replacement.pid == target().pid ? start.addingTimeInterval(1) : start
            r.next = RecordingWindow(replacement, display: 1, hidden: false, launchDate: newLaunch)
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
        defer { r.cleanup() }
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
        defer { r.cleanup() }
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
        defer { r.cleanup() }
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
        defer { r.cleanup() }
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

    @Test func identicalSamplesReuseOnlyThePreviousVerdict() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.duration = 12
        r.frameTime.withLock { $0 = { _ in 0 } }
        let client = try await r.client()
        _ = try await client.tool()
        let result = try await client.finish()
        #expect(try body(result)["video"]?["status"] == "ready")
        #expect(try output(result).count == 3)
        #expect(r.frames.withLock { $0.count } == 5)
        #expect(r.ocrCount.withLock { $0 } == 1)
    }

    @Test func oneChangedPixelInASingleMiddleSampleStillBlocksVideo() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.duration = 12
        r.frameTime.withLock { $0 = { $0 == 6 ? 1 : 0 } }
        r.secretAt.withLock { $0 = 2 }
        let client = try await r.client()
        _ = try await client.tool()
        let result = try body(await client.finish())
        #expect(result["video"]?["status"] == "withheld")
        #expect(result["video"]?["path"] == nil)
        #expect(r.frames.withLock { $0.last } == 6)
        #expect(r.ocrCount.withLock { $0 } == 2)
    }

    @Test func samplingBetweenKeyFramesBlocksPathUntilUserTurnsHidingOff() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.duration = 12
        r.secretAt.withLock { $0 = 3 }
        let client = try await r.client()
        _ = try await client.tool()
        let blocked = try body(await client.finish())
        #expect(blocked["video"]?["status"] == "withheld")
        #expect(blocked["video"]?["path"] == nil)
        #expect(r.frames.withLock { $0.contains(3) })
        r.hide.withLock { $0 = false }
        #expect(try body(await client.finish())["video"]?["status"] == "ready")
        r.hide.withLock { $0 = true }
        #expect(try body(await client.finish())["video"]?["status"] == "withheld")
    }

    @Test func switchingHidingOnDuringExportCannotPublishUncheckedVideo() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.hide.withLock { $0 = false }
        r.failOCR.withLock { $0 = true }
        r.render = { url, _ in
            try Data([1]).write(to: url)
            r.hide.withLock { $0 = true }
        }
        let client = try await r.client()
        _ = try await client.tool()
        try refused(await client.finish(), .policy)
        let checked = try body(await client.finish())
        #expect(checked["video"]?["status"] == "withheld")
        #expect(checked["video"]?["path"] == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.exports.path).isEmpty)
    }

    @Test func temporaryExportBlockAllowsRetryButNeverReturnsACachedPathWhileBlocked() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.canExport = false
        let client = try await r.client()
        _ = try await client.tool()
        try refused(await client.finish(), .saving)
        #expect(r.calls.withLock { $0 } == 0)
        #expect(r.frames.withLock { $0.isEmpty })
        r.canExport = true
        #expect(try body(await client.finish())["video"]?["status"] == "ready")
        r.canExport = false
        try refused(await client.finish(), .saving)
        #expect(r.calls.withLock { $0 } == 1)
    }

    @Test func failedExportDoesNotPublishPartialOrSourceFiles() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.render = { url, _ in
            try Data([7]).write(to: url)
            throw AgentFailure.storage
        }
        let client = try await r.client()
        _ = try await client.tool()
        let result = try await client.finish()
        #expect(try body(result)["video"]?["status"] == "failed")
        #expect(try body(result)["video"]?["path"] == nil)
        #expect(try await client.finish() == result)
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.exports.path).isEmpty)
    }

    @Test func reviewAlsoYieldsToForegroundMedia() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.foreground = true
        let client = try await r.client()
        _ = try await client.tool()
        #expect(try body(await client.finish())["video"]?["status"] == "rendering")
        try await Task.sleep(for: .milliseconds(150))
        #expect(r.frames.withLock { $0.count } == 0)
        #expect(r.ocrCount.withLock { $0 } == 0)
        r.foreground = false
        r.tools.foregroundChanged()
        #expect(try body(await client.finish())["video"]?["status"] == "ready")
        #expect(r.ocrCount.withLock { $0 } == 2)
    }

    @Test func renderingYieldsToUserAndRestartsWithoutPartialFiles() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.wait = .milliseconds(260)
        r.render = { url, progress in
            try Data([7]).write(to: url)
            progress(0.25)
            if r.calls.withLock({ $0 }) == 1 { try await Task.sleep(for: .seconds(10)) }
        }
        let client = try await r.client()
        _ = try await client.tool()
        let partial = try await client.finish()
        #expect(try body(partial)["video"]?["status"] == "rendering")
        #expect(try body(partial)["video"]?["progress"] == .number(0.25))
        #expect(try body(partial)["video"]?["path"] == nil)
        #expect(try output(partial).count == 3)
        r.foreground = true
        r.tools.foregroundChanged()
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.exports.path).isEmpty)
        let waiting = try body(await client.finish())
        #expect(waiting["video"]?["message"]?.string?.contains("Waiting for the user") == true)
        r.foreground = false
        r.tools.foregroundChanged()
        let ready = try await client.finish()
        #expect(try body(ready)["video"]?["status"] == "ready")
        #expect(try await client.finish() == ready)
        #expect(r.calls.withLock { $0 } == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.exports.path) == [r.entry.uuidString + ".mp4"])
    }

    @Test func revokedDeliveryNeverReturnsCachedPaths() async throws {
        for event in ["edit", "disconnect", "history", "delete", "disable", "quit"] {
            let r = Recorder()
            defer { r.cleanup() }
            let client = try await r.client()
            _ = try await client.tool()
            let path = try #require(try body(await client.finish())["video"]?["path"]?.string)
            switch event {
            case "edit": r.tools.revoke(entry: r.entry)
            case "disconnect": await client.close()
            case "history": r.tools.interrupt(.historyOff)
            case "delete": r.tools.revoke(entry: r.entry, deleted: true)
            case "disable": r.tools.interrupt(.disabled)
            default: r.tools.interrupt(.quit)
            }
            #expect(FileManager.default.fileExists(atPath: path) == (event != "delete" && event != "disable"))
            #expect(try await client.finish()["isError"] == true)
            r.tools.revoke(entry: r.entry, deleted: true)
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test func revocationCancelsUnpublishedWork() async throws {
        for event in [RecordingEnd.disabled, .historyOff, .quit] {
            let r = Recorder()
            defer { r.cleanup() }
            r.wait = .milliseconds(220)
            r.render = { url, _ in
                try Data([1]).write(to: url)
                try await Task.sleep(for: .seconds(10))
            }
            let client = try await r.client()
            _ = try await client.tool()
            #expect(try body(await client.finish())["video"]?["status"] == "rendering")
            r.tools.interrupt(event)
            let files = try? FileManager.default.contentsOfDirectory(atPath: r.exports.path)
            #expect(files?.isEmpty != false)
        }
    }

    @Test func interruptedStopCanStartAgainAndIgnoresLateCompletion() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        let client = try await r.client()
        _ = try await client.tool()
        let oldCompletion = try #require(r.completion)
        r.endReason = .interrupted
        #expect(try body(await client.finish())["reason"] == "interrupted")
        #expect(!r.tools.isBusy)
        r.endReason = .agent
        _ = try await client.tool()
        oldCompletion(.agent) { _, _ in
            Issue.record("Late stop must not insert another history entry")
            return nil
        }
        await Task.yield()
        #expect(r.tools.isBusy)
        #expect(try body(await client.finish())["reason"] == "agent")
        #expect(r.stops == [.interrupted, .agent])
    }

    @Test func cancelledWaitAndQuitStillFinishJustOnce() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.holdStop = true
        let client = try await r.client()
        _ = try await client.tool()
        let wait = Task { await r.tools.stopAndWait(.user) }
        wait.cancel()
        await wait.value
        let complete = try #require(r.completion)
        r.tools.interrupt(.quit)
        #expect(r.tools.isBusy)
        complete(.interrupted) { reason, _ in
            r.stops.append(reason)
            return SavedRecording(id: r.entry, duration: 1) { _ in nil }
        }
        complete(.agent) { _, _ in
            Issue.record("Duplicate completion after quit")
            return nil
        }
        await r.tools.stopAndWait(.quit)
        #expect(!r.tools.isBusy)
        #expect(r.stops == [.interrupted])
        try refused(await client.finish(), .expired)
    }

    @Test func discardedInterruptedRecordingIsStillDiscarded() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.endReason = .interrupted
        let client = try await r.client()
        _ = try await client.tool()
        #expect(try body(await client.finish(discard: true))["reason"] == "discarded")
        #expect(r.stops == [.discarded])
    }

    @Test func stalledShutdownReturnsBeforeSavingEnds() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.delaySave = true
        let client = try await r.client()
        _ = try await client.tool()
        await r.tools.stopAndWait(.quit, timeout: .milliseconds(30))
        #expect(r.tools.isBusy)
        await r.tools.stopAndWait(.quit)
        #expect(!r.tools.isBusy)
        #expect(r.stops == [.quit])
    }

    @Test func deadlineIncludesTimeWaitingForUser() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        let client = try await r.client()
        _ = try await client.tool()
        r.foreground = true
        #expect(try body(await client.finish())["video"]?["status"] == "rendering")
        r.advance(601)
        r.foreground = false
        r.tools.foregroundChanged()
        try refused(await client.finish(), .expired)
        #expect(r.calls.withLock { $0 } == 0)
    }

    @Test func historyFailureWithholdsAllContent() async throws {
        let r = Recorder()
        defer { r.cleanup() }
        r.saveFails = true
        let client = try await r.client()
        _ = try await client.tool()
        try refused(await client.finish(), .save)
        try refused(await client.finish(), .save)
        #expect(r.frames.withLock { $0.isEmpty })
    }
}

@MainActor
@Suite struct MovieUploadTests {
    @Test(arguments: ["ready", "hiddenOff", "ocr", "secret", "unfinished", "modified", "during", "expired", "timeout"])
    func requiresSameDeliveredMovieAndCompletedReview(_ scenario: String) async throws {
        let r = Recorder(), spy = UploadSpy()
        defer { r.cleanup() }
        r.uploads = spy
        if scenario == "ocr" { r.failOCR.withLock { $0 = true } }
        if scenario == "secret" { r.secretAt.withLock { $0 = 1 } }
        let client = try await r.client()
        _ = try await client.tool()
        if scenario == "unfinished" { r.foreground = true }
        let finished = try body(await client.finish())
        let path = finished["video"]?["path"]?.string
        if scenario == "ready" {
            r.canExport = false
            let blocked = try await client.pollUpload(r.entry, until: "failed")
            #expect(blocked["message"]?.string == "Blur analysis is still in progress. Try again later.")
            #expect(spy.prompts.isEmpty && spy.sent.isEmpty)
            r.canExport = true
        }
        if scenario == "hiddenOff" { r.hide.withLock { $0 = false } }
        if scenario == "modified" { try Data([1,2]).write(to: URL(fileURLWithPath: try #require(path))) }
        if scenario == "expired" { r.advance(600) }
        if scenario == "timeout" { r.advance(599) }
        spy.onPrompt = {
            if scenario == "during", let path { try? Data([1,2]).write(to: URL(fileURLWithPath: path)) }
            if scenario == "timeout" { r.advance(2) }
            if scenario == "ready" { r.advance(46) }
        }
        let expected = scenario == "ready" ? "completed" : scenario == "timeout" ? "timeout" : "failed"
        let status = try await client.pollUpload(r.entry, until: expected)
        #expect(status["status"]?.string == expected)
        #expect(spy.prompts.count == (["ready","during","timeout"].contains(scenario) ? 1 : 0))
        if scenario == "ready" {
            #expect(spy.preview == Data([42]))
            #expect(spy.sent == [Data([42])])
            #expect(spy.prompts.first?.duration == r.duration)
            #expect(spy.prompts.first?.file.pathExtension == "mp4")
        } else { #expect(spy.sent.isEmpty) }
    }
}
