import AppKit

enum SelectedTextReader {
    /// Maximum total bytes we will materialize and back up before simulating Cmd+C.
    /// Exceeding this aborts the copy fallback so large clipboard payloads are never
    /// materialized on the main thread or clobbered.
    static let maxBackupBytes = 4 * 1_024 * 1_024

    /// Pasteboard types representing lazy/promised items or concealed payloads that
    /// cannot be safely materialized and restored round-trip.
    private static let unsafeBackupTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type"),
        NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"),
        NSPasteboard.PasteboardType("Apple files promise pasteboard type"),
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.concealed"),
    ]

    /// Serializes simulated-copy pasteboard transactions so concurrent translation
    /// requests cannot interleave backups or overwrite each other's clipboard state.
    @MainActor
    private final class CopyTransactionGate {
        private var isBusy = false
        private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            if !isBusy {
                isBusy = true
                return true
            }
            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if !isBusy {
                        isBusy = true
                        continuation.resume(returning: true)
                        return
                    }
                    waiters.append((waiterID, continuation))
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelWaiter(id: waiterID)
                }
            }
        }

        func release() {
            while !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.continuation.resume(returning: true)
                return
            }
            isBusy = false
        }

        private func cancelWaiter(id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(returning: false)
        }
    }

    @MainActor
    private static let copyGate = CopyTransactionGate()

    @MainActor
    static func readSelectedText() async -> String? {
        if let text = accessibilitySelectedText() {
            return text
        }
        return await copySelectedText()
    }

    @MainActor
    private static func accessibilitySelectedText() -> String? {
        let system = AXUIElementCreateSystemWide()
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            system,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        ) == .success else {
            return nil
        }
        guard let focusedValue else { return nil }
        let focused = focusedValue as! AXUIElement

        var selectedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focused,
            kAXSelectedTextAttribute as CFString,
            &selectedValue
        ) == .success else {
            return nil
        }
        return cleaned(selectedValue as? String)
    }

    @MainActor
    static func copySelectedText(
        pasteboard: NSPasteboard = .general,
        postCopy: @MainActor () -> Void = postCopyShortcut,
        pollInterval: Duration = .milliseconds(15),
        maxWait: Duration = .milliseconds(120),
        maxBackupBytes: Int = SelectedTextReader.maxBackupBytes
    ) async -> String? {
        guard await copyGate.acquire() else { return nil }
        defer { copyGate.release() }

        guard !Task.isCancelled else { return nil }

        guard let backup = safelyBackupPasteboard(pasteboard, maxBytes: maxBackupBytes) else {
            // Clipboard contains promised/oversized content or changed mid-backup;
            // abort without touching the user's clipboard.
            return nil
        }

        guard !Task.isCancelled, pasteboard.changeCount == backup.changeCount else {
            return nil
        }

        pasteboard.clearContents()
        let clearedChangeCount = pasteboard.changeCount
        postCopy()

        // Once Cmd+C has been posted, finish the bounded wait inside `copyGate` even
        // if the caller cancels so a delayed write from the foreground app cannot
        // clobber the restored clipboard or leak into the next translation request.
        let deadline = ContinuousClock.now + maxWait
        var observedCopyChangeCount: Int?
        var wasCancelled = Task.isCancelled
        while ContinuousClock.now < deadline {
            if pasteboard.changeCount != clearedChangeCount {
                observedCopyChangeCount = pasteboard.changeCount
                break
            }
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { break }
            let step = remaining < pollInterval ? remaining : pollInterval
            if wasCancelled || Task.isCancelled {
                wasCancelled = true
                await sleepUncancelled(for: step)
            } else {
                do {
                    try await Task.sleep(for: step)
                } catch {
                    wasCancelled = true
                    let postCancelRemaining = deadline - ContinuousClock.now
                    if postCancelRemaining > .zero, pasteboard.changeCount == clearedChangeCount {
                        let settleStep = postCancelRemaining < pollInterval ? postCancelRemaining : pollInterval
                        await sleepUncancelled(for: settleStep)
                    }
                }
            }
        }
        if observedCopyChangeCount == nil, pasteboard.changeCount != clearedChangeCount {
            observedCopyChangeCount = pasteboard.changeCount
        }
        wasCancelled = wasCancelled || Task.isCancelled

        // Require a single trusted pasteboard change (`clearedChangeCount + 1`) for
        // both reading and restoring, and re-verify `changeCount` after reading the
        // string so concurrent user copies are never returned or overwritten.
        let expectedCopyChangeCount = clearedChangeCount + 1
        let preReadChangeCount = pasteboard.changeCount
        let copied: String?
        if !wasCancelled,
           observedCopyChangeCount == expectedCopyChangeCount,
           preReadChangeCount == expectedCopyChangeCount {
            let candidate = cleaned(pasteboard.string(forType: .string))
            if pasteboard.changeCount == expectedCopyChangeCount {
                copied = candidate
            } else {
                copied = nil
            }
        } else {
            copied = nil
        }

        let finalChangeCount = pasteboard.changeCount
        let canSafelyRestore = finalChangeCount == clearedChangeCount
            || (observedCopyChangeCount == expectedCopyChangeCount && finalChangeCount == expectedCopyChangeCount)
        if canSafelyRestore {
            pasteboard.clearContents()
            if !backup.items.isEmpty {
                pasteboard.writeObjects(backup.items)
            }
        }

        return wasCancelled ? nil : copied
    }

    private static func sleepUncancelled(for duration: Duration) async {
        await Task {
            try? await Task.sleep(for: duration)
        }.value
    }

    private struct PasteboardBackup {
        let changeCount: Int
        let items: [NSPasteboardItem]
    }

    @MainActor
    private static func safelyBackupPasteboard(
        _ pasteboard: NSPasteboard,
        maxBytes: Int
    ) -> PasteboardBackup? {
        let initialChangeCount = pasteboard.changeCount
        let sourceItems = pasteboard.pasteboardItems ?? []
        if sourceItems.isEmpty, !(pasteboard.types ?? []).isEmpty {
            return nil
        }
        var savedItems: [NSPasteboardItem] = []
        savedItems.reserveCapacity(sourceItems.count)
        var totalBytes = 0

        for item in sourceItems {
            let types = item.types
            if types.contains(where: { unsafeBackupTypes.contains($0) }) {
                return nil
            }
            let copy = NSPasteboardItem()
            for type in types {
                guard pasteboard.changeCount == initialChangeCount else { return nil }
                // Abort simulated copy if any representation cannot be read or written
                // into the backup so the user's clipboard never loses representations.
                guard let data = item.data(forType: type) else { return nil }
                totalBytes += data.count
                if totalBytes > maxBytes {
                    return nil
                }
                guard copy.setData(data, forType: type) else { return nil }
            }
            savedItems.append(copy)
        }

        guard pasteboard.changeCount == initialChangeCount else { return nil }
        return PasteboardBackup(changeCount: initialChangeCount, items: savedItems)
    }

    private static func postCopyShortcut() {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private static func cleaned(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
