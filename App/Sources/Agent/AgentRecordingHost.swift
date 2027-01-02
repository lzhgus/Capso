import os
import AgentKit
import AppKit
import AVFoundation
import CaptureKit
import EffectsKit
import EditorKit
import ExportKit
import RecordingKit
@preconcurrency import ScreenCaptureKit
import SharedKit

extension RecordingCoordinator {
    /// The start check still needs the current title. During recording use the
    /// single-window query only when both owner names agree with the approved app.
    nonisolated private static func monitoredWindow(_ target: AgentWindow) async throws -> (AgentWindow, CGRect)? {
        guard let row = ScreenRecorder.windowDescription(target.id),
              let pid = row[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        guard pid == target.pid else { throw AgentFailure.windowChanged }
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              let bundle = app.bundleIdentifier, let name = row[kCGWindowOwnerName as String] as? String,
              name == target.app, name == app.localizedName,
              let bounds = row[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
        let window = AgentWindow(id: target.id, pid: pid, bundleID: bundle, app: name, title: "",
                                 size: rect.size, onScreen: row[kCGWindowIsOnscreen as String] as? Bool == true)
        return (window, rect)
    }

    func recordingTools(history: HistoryCoordinator, exportDirectory: URL?) -> RecordingTools {
        RecordingTools(exportDirectory: exportDirectory, inspect: { target, phase in
            let current: AgentWindow
            let rect: CGRect
            if phase == .monitoring, let snapshot = try await Self.monitoredWindow(target) {
                (current, rect) = snapshot
            } else {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                guard let window = content.windows.first(where: { $0.windowID == target.id }) else { return nil }
                current = AgentWindow(WindowInfo(from: window))
                rect = window.frame
            }
            let screen = self.screenWithLargestIntersection(forGlobalTopLeftRect: rect)
            let app = NSRunningApplication(processIdentifier: current.pid)
            return RecordingWindow(current, display: screen?.displayID, hidden: app?.isHidden == true,
                                   launchDate: app?.launchDate)
        }, start: { consent, stop, completion in
            guard let fallback = NSScreen.main, let top = NSScreen.screens.first?.frame.maxY else {
                throw RecordingFailure.start
            }
            let target = consent.window
            let source = AgentRecordingSource(agentName: consent.agent, appName: target.app,
                                              bundleID: target.bundleID, windowTitle: target.title)
            let recorder = ScreenRecorder()
            var frame = CGRect.zero
            recorder.validateWindow = { window in
                let current = AgentWindow(WindowInfo(from: window))
                guard current.pid == target.pid, current.bundleID == target.bundleID,
                      current.app == target.app, current.title == target.title, current.size == target.size,
                      current.onScreen, history.recordsAnnotations else { throw AgentFailure.windowChanged }
                frame = window.frame
            }
            let session: AgentWindowRecording
            var controls: RecordingControlsWindow?
            do {
                session = try await self.startAgentRecording(windowID: target.id, size: target.size,
                                                            source: source, driver: recorder) { outcome in
                    controls?.close()
                    let end: RecordingEnd = switch outcome.reason {
                    case .stopped: .agent
                    case .lowDiskSpace: .disk
                    case .windowClosed: .closed
                    case .interrupted: .interrupted
                    }
                    completion(end) { reason, id in
                        try await self.finalizeRecording(outcome, reason: reason, id: id, source: source, history: history)
                    }
                }
            } catch AgentWindowRecording.StartError.lowDiskSpace {
                throw RecordingFailure.disk
            } catch AgentWindowRecording.StartError.noPermission {
                throw AgentFailure.screenPermission
            } catch RecordingError.windowNotFound {
                throw AgentFailure.windowChanged
            } catch RecordingError.alreadyRecording {
                throw AgentFailure.captureBusy
            }
            let screen = self.screenWithLargestIntersection(forGlobalTopLeftRect: frame) ?? fallback
            frame.origin.y = top - frame.maxY
            let app = ApprovalCenter.cleanLabel(target.app)
            let label = String(localized: "\(consent.agent) is recording \(app)")
            controls = RecordingControlsWindow(recordingFrame: frame, screen: screen, recorder: recorder,
                                               onStop: stop, onRestart: {}, onDelete: {}, recordingLabel: label)
            controls?.hidesOnDeactivate = false
            controls?.orderFrontRegardless()
            return RecordingHandle(pixels: recorder.videoPixelSize, noPicture: { recorder.pictureUnavailable },
                                   mark: { x, y, kind in
                let event: CursorEventType = switch kind {
                case .click: .leftClick
                case .rightClick: .rightClick
                case .type: .keyDown
                }
                return session.report(x: x, y: y, type: event)
            }, stop: { session.stop() })
        })
    }

    func finalizeRecording(_ outcome: AgentWindowRecording.Outcome, reason: RecordingEnd, id: UUID,
                           source: AgentRecordingSource, history: HistoryCoordinator,
                           defaults: UserDefaults = .standard,
                           notify: @MainActor (String, String) -> Void = CaptureCoordinator.postNotification) async throws -> SavedRecording? {
        if case .failure(RecordingError.noFramesCaptured) = outcome.recording {
            if reason == .discarded { return nil }
            notify(String(localized: "Couldn't save recording"), String(localized: "No video frames were recorded."))
            throw RecordingFailure.noFrames
        }
        if case .failure(let error as UnfinishedAgentRecording) = outcome.recording {
            if reason == .discarded {
                InterruptedRecording.forget(error.fileURL, defaults: defaults)
                try Self.discardRecording(video: error.fileURL, cursor: outcome.cursorURL)
                return nil
            }
            notify(String(localized: "Couldn't save recording"),
                   String(localized: "The recording couldn’t be saved to History. The file is still here. Reopen Capso to recover it."))
            throw RecordingFailure.save
        }
        let result = try outcome.recording.get()
        if reason == .discarded {
            InterruptedRecording.forget(result.fileURL, defaults: defaults)
            try Self.discardRecording(video: result.fileURL, cursor: outcome.cursorURL)
            return nil
        }
        let timing = OSSignposter(subsystem: "com.awesomemacapps.capso", category: "AgentRecording")
        timing.emitEvent("History save started")
        InterruptedRecording.associate(result.fileURL, with: id, defaults: defaults)
        let info = HistoryRecordingInfo(showsCursor: true, recordingAreaWidth: result.size.width,
                                        recordingAreaHeight: result.size.height)
        guard reason != .historyOff, history.settings.historyEnabled,
              let url = await history.saveAgentRecording(id: id, url: result.fileURL, cursor: outcome.cursorURL,
                                                         info: info, source: source) else {
            if reason != .historyOff && history.settings.historyEnabled {
                notify(
                    String(localized: "Couldn't save recording"),
                    String(localized: "The recording couldn’t be saved to History. The file is still here. Reopen Capso to recover it.")
                )
                throw RecordingFailure.save
            }
            if let saved = await exportRecording(result.fileURL, format: .video) {
                InterruptedRecording.forget(result.fileURL, defaults: defaults)
                if let cursor = outcome.cursorURL { try? FileManager.default.removeItem(at: cursor) }
                let folder = saved.deletingLastPathComponent().path
                notify(String(localized: "Recording saved"),
                       String(localized: "The recording was saved to \(folder) instead of History."))
            } else {
                notify(String(localized: "Couldn't save recording"), result.fileURL.path)
            }
            throw RecordingFailure.historyOff
        }
        timing.emitEvent("History saved")
        InterruptedRecording.forget(result.fileURL, defaults: defaults)
        try? Self.discardRecording(video: result.fileURL, cursor: outcome.cursorURL)
        if reason == .disconnected {
            notify(String(localized: "Recording saved"),
                   String(localized: "\(source.agentName) disconnected. The recording is in History."))
        }
        let duration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? result.duration
        let hasCursor = outcome.cursorURL != nil
        return SavedRecording(id: id, duration: duration, available: {
            history.recordsAnnotations && FileManager.default.fileExists(atPath: url.path)
                && (try? history.containsRecording(id)) == true
        }, canExport: {
            !history.blurAnalysisInProgress(for: id)
        }, export: { destination, progress in
            let folder = url.deletingLastPathComponent()
            let manifest = try CapsoProjectBundle.loadManifest(
                from: folder.appendingPathComponent(HistoryRecordingSource.projectFileName),
                rebindingVideoURL: url, cursorTelemetryURL: hasCursor
                    ? folder.appendingPathComponent(HistoryRecordingSource.cursorFileName) : nil
            )
            _ = try await RecordingProjectExporter(project: manifest.project).export(
                format: .mp4, quality: .maximum, codec: .h264, destination: destination,
                progress: progress, status: { _ in }
            )
        }) { time in
            await Self.recordingFrame(url, at: time)
        }
    }

    nonisolated static func recordingFrame(_ url: URL, at time: Double) async -> CGImage? {
        // Recognize at source resolution before the shared image renderer scales down.
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let timestamp = CMTime(seconds: time, preferredTimescale: 600)
        guard let frame = try? await generator.image(at: timestamp) else { return nil }
        return frame.image
    }

    static func discardRecording(video: URL, cursor: URL?) throws {
        let files = [video, cursor].compactMap { $0 }
        for url in files { try? FileManager.default.removeItem(at: url) }
        if files.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            throw RecordingFailure.discard
        }
    }
}
