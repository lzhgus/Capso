import AppKit
import QuartzCore
@preconcurrency import ScreenCaptureKit

/// Hides desktop icons by covering them with each screen's wallpaper. The cover
/// sits just above the icon layer and below every app window, ignores the mouse,
/// and shows up in screenshots and recordings like the real desktop would.
@MainActor
final class DesktopIconsCover {
    typealias WallpaperProvider = @MainActor ([NSScreen]) async -> [CGImage?]

    /// Turned on from the menu bar or an automation URL.
    private(set) var isHiddenManually = false
    /// Turned on for the length of a recording.
    private var isHiddenForRecording = false
    private var isShowing = false
    private var windows: [NSWindow] = []
    private var observers: [NSObjectProtocol] = []
    private var rebuildGeneration: UInt64 = 0
    private var rebuildTask: Task<Void, Never>?
    private let wallpaperProvider: WallpaperProvider

    var areIconsHidden: Bool { isHiddenManually || isHiddenForRecording }
    var windowsForTesting: [NSWindow] { windows }

    init(wallpaperProvider: WallpaperProvider? = nil) {
        self.wallpaperProvider = wallpaperProvider ?? { screens in
            await Self.wallpaperImages(for: screens)
        }
    }

    func setHiddenManually(_ hidden: Bool) {
        isHiddenManually = hidden
        update()
    }

    func setHiddenForRecording(_ hidden: Bool) {
        isHiddenForRecording = hidden
        update()
    }

    /// Updates recording hide state and, when enabling, waits for wallpaper
    /// capture and cover window presentation to finish before returning.
    func setHiddenForRecordingAndWait(_ hidden: Bool) async {
        isHiddenForRecording = hidden
        update()
        guard hidden else { return }
        while areIconsHidden, !Task.isCancelled, let task = rebuildTask {
            await task.value
        }
    }

    /// Triggers a window rebuild (used internally and in tests to verify
    /// seamless replacement across Space / display changes).
    @discardableResult
    func rebuildWindowsNowForTesting() -> Task<Void, Never>? {
        guard isShowing else { return nil }
        return rebuildWindows()
    }

    private func update() {
        if areIconsHidden {
            if !isShowing { show() }
        } else {
            if isShowing || !windows.isEmpty { hide() }
        }
    }

    private func show() {
        guard !isShowing else { return }
        isShowing = true
        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.rebuildWindows() }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.rebuildWindows() }
            },
        ]
        _ = rebuildWindows()
    }

    private func hide() {
        isShowing = false
        rebuildGeneration &+= 1
        rebuildTask?.cancel()
        rebuildTask = nil
        observers.forEach {
            NSWorkspace.shared.notificationCenter.removeObserver($0)
            NotificationCenter.default.removeObserver($0)
        }
        observers = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        windows.forEach { $0.orderOut(nil) }
        CATransaction.commit()
        windows = []
    }

    @discardableResult
    private func rebuildWindows() -> Task<Void, Never> {
        rebuildGeneration &+= 1
        let generation = rebuildGeneration
        rebuildTask?.cancel()

        // Capture replacement wallpapers BEFORE ordering out any existing cover
        // windows so desktop icons never flash back between Space/display changes.
        let screens = NSScreen.screens
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let images = await self.wallpaperProvider(screens)
            guard !Task.isCancelled, self.rebuildGeneration == generation, self.areIconsHidden else {
                if self.rebuildGeneration == generation {
                    self.rebuildTask = nil
                }
                return
            }

            let oldWindows = self.windows
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let newWindows = zip(screens, images).map { screen, image -> NSWindow in
                let window = self.makeWindow(for: screen)
                if let image {
                    window.contentView?.layer?.contents = image
                    window.contentView?.layer?.contentsGravity = .resizeAspectFill
                    window.contentView?.layer?.contentsScale = screen.backingScaleFactor
                    window.alphaValue = 1
                    window.displayIfNeeded()
                    window.orderFrontRegardless()
                } else {
                    // Keep alpha at 0 when wallpaper capture fails so we never flash solid gray.
                    window.alphaValue = 0
                }
                return window
            }
            for oldWindow in oldWindows {
                oldWindow.orderOut(nil)
            }
            CATransaction.commit()
            CATransaction.flush()

            self.windows = newWindows
            self.rebuildTask = nil
        }
        rebuildTask = task
        return task
    }

    /// Captures the system's own wallpaper window for each screen, which works
    /// for every kind of wallpaper (photos, dynamic, colours, shuffles).
    private static func wallpaperImages(for screens: [NSScreen]) async -> [CGImage?] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return screens.map { _ in nil }
        }
        // The wallpaper window belongs to the Dock (WindowManager on newer macOS)
        // and sits at or just below the desktop window level.
        let desktopLevel = Int(CGWindowLevelForKey(.desktopWindow))
        let owners: Set<String> = ["com.apple.dock", "com.apple.WindowManager"]
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        struct CaptureJob: Sendable {
            let index: Int
            let window: SCWindow
            let pixelWidth: Int
            let pixelHeight: Int
        }
        var jobs: [CaptureJob] = []
        jobs.reserveCapacity(screens.count)
        for (index, screen) in screens.enumerated() {
            let f = screen.frame
            let globalFrame = CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
            guard let window = content.windows.first(where: {
                $0.windowLayer <= desktopLevel && $0.frame == globalFrame
                    && owners.contains($0.owningApplication?.bundleIdentifier ?? "")
            }) else {
                continue
            }
            jobs.append(CaptureJob(
                index: index,
                window: window,
                pixelWidth: Int(f.width * screen.backingScaleFactor),
                pixelHeight: Int(f.height * screen.backingScaleFactor)
            ))
        }

        var images: [CGImage?] = Array(repeating: nil, count: screens.count)
        guard !jobs.isEmpty else { return images }

        await withTaskGroup(of: (Int, CGImage?).self) { group in
            for job in jobs {
                group.addTask {
                    let config = SCStreamConfiguration()
                    config.width = job.pixelWidth
                    config.height = job.pixelHeight
                    config.showsCursor = false
                    let captured = try? await SCScreenshotManager.captureImage(
                        contentFilter: SCContentFilter(desktopIndependentWindow: job.window),
                        configuration: config
                    )
                    return (job.index, captured)
                }
            }
            for await (index, image) in group {
                images[index] = image
            }
        }
        return images
    }

    private func makeWindow(for screen: NSScreen) -> NSWindow {
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        // Desktop widgets sit up to two levels above the icons.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 3)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.isOpaque = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.13, blue: 0.15, alpha: 1)
        // Stays invisible until the wallpaper has been captured, to avoid a flash.
        window.alphaValue = 0

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        window.contentView = view
        window.setFrame(screen.frame, display: false)
        return window
    }
}
