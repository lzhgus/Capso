import AVFoundation
import EditorKit
import SpeechKit
import XCTest
@testable import Capso

@MainActor
final class EditorSilenceCutTests: XCTestCase {
    private var video: URL!

    /// Sound during 0–2, 4–5 and 7–8 seconds.
    override func setUp() async throws {
        video = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 8, audio: { @Sendable _, time in
            let isLoud = time < 2 || (4..<5).contains(time) || time >= 7
            let phase: Double = 2 * .pi * 440 * time
            return isLoud ? Float(0.3 * sin(phase)) : 0
        })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: video)
    }

    private func makeCoordinator(trims: [TrimRegion] = [], isMuted: Bool = false) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                showsCursor: false,
                videoDuration: 8,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                trimRegions: trims,
                backgroundStyle: BackgroundStyle(enabled: false),
                audioTracks: [AudioTrackMix(id: 0, label: "Audio", isMuted: isMuted)]
            ),
            outputFormat: .mp4
        )
    }

    private func assertTrims(
        _ coordinator: EditorCoordinator, _ expected: [(Double, Double)], file: StaticString = #filePath, line: UInt = #line
    ) {
        let trims = coordinator.project.trimRegions
        XCTAssertEqual(trims.count, expected.count, file: file, line: line)
        for (trim, range) in zip(trims, expected) {
            XCTAssertEqual(trim.startTime, range.0, accuracy: 0.06, file: file, line: line)
            XCTAssertEqual(trim.endTime, range.1, accuracy: 0.06, file: file, line: line)
        }
    }

    func testAllSilencesAreOneUndoStep() async {
        let coordinator = makeCoordinator()
        let original = coordinator.project
        coordinator.seek(to: 3)

        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 2)
        XCTAssertFalse(coordinator.isDetectingSilences)
        assertTrims(coordinator, [(2.15, 3.85), (5.15, 6.85)])
        XCTAssertEqual(coordinator.project.effectiveDuration, 4.6, accuracy: 0.2)
        XCTAssertEqual(coordinator.currentTime, 3.85, accuracy: 0.06)
        let cut = coordinator.project

        coordinator.undo()
        XCTAssertEqual(coordinator.project, original)
        XCTAssertEqual(coordinator.project.effectiveDuration, 8)
        XCTAssertFalse(coordinator.canUndo)
        coordinator.redo()
        XCTAssertEqual(coordinator.project, cut)
    }

    func testCuttingAgainChangesNothing() async {
        let coordinator = makeCoordinator()
        await coordinator.cutSilences()
        let cut = coordinator.project
        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(coordinator.project, cut)
        coordinator.undo()
        XCTAssertFalse(coordinator.canUndo)
    }

    func testJoinsExistingTrims() async {
        let head = TrimRegion(startTime: 0, endTime: 3)
        let covering = TrimRegion(startTime: 5, endTime: 7)
        let coordinator = makeCoordinator(trims: [covering, head])
        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 1)
        assertTrims(coordinator, [(0, 3.85), (5, 7)])
        XCTAssertEqual(coordinator.project.trimRegions.map(\.id), [head.id, covering.id])
    }

    func testNeverRemovesEverything() async {
        let trims = [TrimRegion(startTime: 0, endTime: 2.5), TrimRegion(startTime: 3.8, endTime: 8)]
        let coordinator = makeCoordinator(trims: trims)
        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(coordinator.project.trimRegions, trims)
    }

    func testDoesNothingWhileBusyOrMuted() async {
        let exporting = makeCoordinator()
        exporting.isExporting = true
        var count = await exporting.cutSilences()
        XCTAssertEqual(count, 0)

        let muted = makeCoordinator(isMuted: true)
        count = await muted.cutSilences()
        XCTAssertEqual(count, 0)

        let coordinator = makeCoordinator()
        async let first = coordinator.cutSilences()
        async let second = coordinator.cutSilences()
        let counts = await [first, second]
        XCTAssertEqual(counts.sorted(), [0, 2])
    }

    func testZoomAtThePlayhead() throws {
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.currentZoomTransform, .identity)
        coordinator.addZoomSegment(at: 2)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        coordinator.setZoomFocusMode(id: id, mode: .manual(x: 0.5, y: 0.5))
        coordinator.seek(to: 3.5)
        XCTAssertEqual(coordinator.currentZoomTransform, FrameTransform(scale: 1.5, translateX: 0.5, translateY: 0.5))
        coordinator.setZoomLevel(id: id, level: 2.5)
        XCTAssertEqual(coordinator.currentZoomTransform.scale, 2.5)
        coordinator.seek(to: 6)
        XCTAssertEqual(coordinator.currentZoomTransform, .identity)
        coordinator.undo()
        coordinator.seek(to: 3.5)
        XCTAssertEqual(coordinator.currentZoomTransform.scale, 1.5)
    }

    func testAcousticReanalyzeClearsStaleCandidatesAndCancelStopsAnalysisAndPreview() async throws {
        actor CallGate {
            private var invocation = 0
            private var pendingContinuations: [Int: CheckedContinuation<[AcousticCutCandidate], Error>] = [:]
            private var arrivedWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
            private var exitedCalls: Set<Int> = []
            private var exitWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

            func next(firstResult: [AcousticCutCandidate]) async throws -> [AcousticCutCandidate] {
                invocation += 1
                let currentCall = invocation
                if currentCall == 1 {
                    exitedCalls.insert(currentCall)
                    return firstResult
                }
                let result = try await withCheckedThrowingContinuation { continuation in
                    pendingContinuations[currentCall] = continuation
                    if let waiters = arrivedWaiters.removeValue(forKey: currentCall) {
                        for waiter in waiters {
                            waiter.resume()
                        }
                    }
                }
                exitedCalls.insert(currentCall)
                if let waiters = exitWaiters.removeValue(forKey: currentCall) {
                    for waiter in waiters {
                        waiter.resume()
                    }
                }
                return result
            }

            func waitForArrival(of call: Int) async {
                if pendingContinuations[call] != nil || exitedCalls.contains(call) { return }
                await withCheckedContinuation { continuation in
                    arrivedWaiters[call, default: []].append(continuation)
                }
            }

            func resume(call: Int, with result: [AcousticCutCandidate]) {
                pendingContinuations.removeValue(forKey: call)?.resume(returning: result)
            }

            func waitForExit(of call: Int) async {
                if exitedCalls.contains(call) { return }
                await withCheckedContinuation { continuation in
                    exitWaiters[call, default: []].append(continuation)
                }
            }
        }

        let staleCandidate = AcousticCutCandidate(
            kind: .silencePause,
            startTime: 1.0,
            endTime: 2.0,
            label: "Stale pause",
            isSelected: true
        )
        let lateCandidate = AcousticCutCandidate(
            kind: .silencePause,
            startTime: 3.0,
            endTime: 4.0,
            label: "Late",
            isSelected: true
        )
        let gate = CallGate()
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            acousticAnalyzer: { _, _, _ in
                try await gate.next(firstResult: [staleCandidate])
            },
            htmlFrameRasterizer: nil
        )

        let coordinator = EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                showsCursor: false,
                videoDuration: 8,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                backgroundStyle: BackgroundStyle(enabled: false),
                audioTracks: [AudioTrackMix(id: 0, label: "Audio", isMuted: false)]
            ),
            outputFormat: .mp4,
            services: services
        )

        // First analysis produces a candidate.
        await coordinator.analyzeAcousticCuts()
        XCTAssertEqual(coordinator.acousticCandidates.count, 1)

        // Start preview audition, then trigger re-analysis.
        coordinator.previewAcousticCandidate(staleCandidate)
        coordinator.startAcousticAnalysis()

        // Stale candidates must be cleared synchronously and preview stopped.
        XCTAssertTrue(coordinator.acousticCandidates.isEmpty)
        XCTAssertFalse(coordinator.isPlaying)

        await gate.waitForArrival(of: 2)
        XCTAssertTrue(coordinator.isAnalyzingAcoustics)

        // Guard: applying cuts while analysis is in flight does nothing even if candidates were injected.
        coordinator.acousticCandidates = [staleCandidate]
        coordinator.applySelectedAcousticCuts()
        XCTAssertTrue(coordinator.project.trimRegions.isEmpty)

        // Cancelling on sheet dismiss stops analysis and playback.
        coordinator.cancelAcousticAnalysis()
        XCTAssertFalse(coordinator.isAnalyzingAcoustics)
        XCTAssertFalse(coordinator.isPlaying)

        // Unblock the cancelled `startAcousticAnalysis()` worker and wait for the analyzer closure to exit.
        await gate.resume(call: 2, with: [lateCandidate])
        await gate.waitForExit(of: 2)
        XCTAssertEqual(coordinator.acousticCandidates, [staleCandidate])

        // Deterministically verify `analyzeAcousticCuts()` ignores a late result after cancellation
        // by awaiting the analysis task handle directly (no fixed wall-clock sleep).
        let cancelledAnalysisTask = Task { @MainActor in
            await coordinator.analyzeAcousticCuts()
        }
        await gate.waitForArrival(of: 3)
        XCTAssertTrue(coordinator.isAnalyzingAcoustics)
        coordinator.acousticCandidates = [staleCandidate]
        coordinator.cancelAcousticAnalysis()
        XCTAssertFalse(coordinator.isAnalyzingAcoustics)

        await gate.resume(call: 3, with: [lateCandidate])
        await cancelledAnalysisTask.value
        XCTAssertEqual(coordinator.acousticCandidates, [staleCandidate])
    }
}
