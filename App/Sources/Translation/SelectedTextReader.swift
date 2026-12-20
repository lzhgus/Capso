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

        // Wait in bounded increments until the frontmost app writes the selection
        // or the deadline/cancellation arrives.
        let deadline = ContinuousClock.now + maxWait
        var observedCopyChangeCount: Int?
        while ContinuousClock.now < deadline {
            if pasteboard.changeCount != clearedChangeCount {
                observedCopyChangeCount = pasteboard.changeCount
                break
            }
            do {
                try await Task.sleep(for: pollInterval)
            } catch {
                // Task cancelled during wait: still run safe restore below.
                break
            }
        }
        if observedCopyChangeCount == nil, pasteboard.changeCount != clearedChangeCount {
            observedCopyChangeCount = pasteboard.changeCount
        }

        let wasCancelled = Task.isCancelled
        let currentChangeCount = pasteboard.changeCount
        let copied: String?
        if !wasCancelled, let observedCopyChangeCount, currentChangeCount == observedCopyChangeCount {
            copied = cleaned(pasteboard.string(forType: .string))
        } else {
            copied = nil
        }

        // Only restore if the pasteboard still reflects this transaction (either
        // untouched since clear, or a single copy event from our Cmd+C). If another
        // concurrent write occurred, preserve the newer clipboard content.
        let expectedFinalChangeCount = observedCopyChangeCount ?? clearedChangeCount
        let isSingleCopyTransaction = currentChangeCount == clearedChangeCount
            || (currentChangeCount == expectedFinalChangeCount && currentChangeCount == clearedChangeCount + 1)
        if isSingleCopyTransaction {
            pasteboard.clearContents()
            if !backup.items.isEmpty {
                pasteboard.writeObjects(backup.items)
            }
        }

        return wasCancelled ? nil : copied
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
                guard let data = item.data(forType: type) else { continue }
                totalBytes += data.count
                if totalBytes > maxBytes {
                    return nil
                }
                copy.setData(data, forType: type)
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
