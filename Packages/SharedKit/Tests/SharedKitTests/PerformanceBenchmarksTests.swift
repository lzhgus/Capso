import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import SharedKit

@inline(never)
private func blackhole<T>(_ value: T) {
    withUnsafePointer(to: value) { ptr in
        _ = ptr.pointee
    }
}

private func measureBench(
    _ name: String,
    iterations: Int,
    warmup: Int = 2,
    _ body: () throws -> Int
) rethrows {
    var sink = 0
    for _ in 0..<warmup {
        sink &+= try body()
    }
    let clock = ContinuousClock()
    let start = clock.now
    for _ in 0..<iterations {
        sink &+= try body()
    }
    let elapsed = clock.now - start
    blackhole(sink)

    let totalSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
    let totalMs = totalSeconds * 1_000.0
    let perOpUs = (totalSeconds * 1_000_000.0) / Double(iterations)
    let opsPerSec = Double(iterations) / max(totalSeconds, 1e-12)
    print(String(
        format: "BENCH|%-42s|iters=%6d|total=%8.3f ms|per_op=%9.3f us|throughput=%12.1f ops/s",
        (name as NSString).utf8String!,
        iterations,
        totalMs,
        perOpUs,
        opsPerSec
    ))
}

private func makeTestImage(width: Int, height: Int) throws -> CGImage {
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(CGColor(red: 0.95, green: 0.35, blue: 0.25, alpha: 1))
    ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
    return try #require(ctx.makeImage())
}

@Suite("SharedKit PerformanceBenchmarks", .serialized)
struct SharedKitPerformanceBenchmarks {
    @Test("Benchmark SquareCenterLockShortcut.unshiftedCharacter")
    func benchmarkUnshiftedCharacter() {
        let keys: [UInt16] = [
            UInt16(kVK_ANSI_A), UInt16(kVK_ANSI_C), UInt16(kVK_ANSI_S),
            UInt16(kVK_ANSI_Z), UInt16(kVK_ANSI_Semicolon), UInt16(kVK_ANSI_Minus),
            UInt16(kVK_ANSI_1), UInt16(kVK_ANSI_Slash),
        ]
        var idx = 0
        measureBench("SquareCenterLockShortcut.unshiftedChar", iterations: 20_000, warmup: 50) {
            let ch = SquareCenterLockShortcut.unshiftedCharacter(for: keys[idx & 7])
            idx &+= 1
            return ch?.utf8.count ?? 0
        }
    }

    @Test("Benchmark DiagnosticLogger async batch and crash sync writes")
    func benchmarkDiagnosticLogger() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bench-diag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let asyncURL = dir.appendingPathComponent("async.log")
        measureBench("DiagnosticLogger.append(1000)+flush", iterations: 3, warmup: 1) {
            try? FileManager.default.removeItem(at: asyncURL)
            for i in 0..<1000 {
                DiagnosticLogger.append("Capture frame event idx=\(i) status=ok", category: "Capture", fileURL: asyncURL)
            }
            DiagnosticLogger.flush()
            return 1000
        }

        let syncURL = dir.appendingPathComponent("sync.log")
        measureBench("DiagnosticLogger.appendSyncForCrash", iterations: 200, warmup: 5) {
            DiagnosticLogger.appendSynchronouslyForCrash("Crash frame trace", category: "Crash", fileURL: syncURL)
            return 1
        }
    }

    @Test("Benchmark FileNaming")
    func benchmarkFileNaming() {
        let date = Date(timeIntervalSince1970: 1_705_348_800)
        let baseDir = URL(fileURLWithPath: "/tmp/capso-bench", isDirectory: true)

        measureBench("FileNaming.generateFileName(default)", iterations: 10_000, warmup: 100) {
            let name = FileNaming.generateFileName(
                for: .screenshot,
                format: .png,
                date: date,
                sourceAppName: "Visual Studio Code",
                sourceWindowTitle: "AppSettings.swift — Capso"
            )
            return name.utf8.count
        }

        measureBench("FileNaming.generateFileName(custom)", iterations: 10_000, warmup: 100) {
            let name = FileNaming.generateFileName(
                for: .screenshot,
                format: .jpeg,
                date: date,
                sourceAppName: "Foo/Bar:Beta",
                sourceWindowTitle: "Doc/One:Draft",
                template: "{app}-{window}-{date}-{time}-{random}"
            )
            return name.utf8.count
        }

        measureBench("FileNaming.monthlyDirectory", iterations: 10_000, warmup: 100) {
            let url = FileNaming.monthlyDirectory(in: baseDir, date: date)
            return url.path.utf8.count
        }
    }

    @Test("Benchmark ScreenshotTimestampFormat and Renderer")
    func benchmarkTimestamp() throws {
        let date = Date(timeIntervalSince1970: 1_705_348_800)
        let formats = ScreenshotTimestampFormat.allCases
        var idx = 0
        measureBench("ScreenshotTimestampFormat.string", iterations: 10_000, warmup: 100) {
            let s = formats[idx & 3].string(from: date)
            idx &+= 1
            return s.utf8.count
        }

        let img = try makeTestImage(width: 1920, height: 1080)
        let opts = ScreenshotTimestampOptions(
            isEnabled: true,
            position: .bottomRight,
            format: .dateTime,
            colorHex: "#FFFFFF",
            fontSize: 20
        )
        measureBench("ScreenshotTimestampRenderer.render(1080p)", iterations: 20, warmup: 2) {
            let out = ScreenshotTimestampRenderer.render(image: img, date: date, options: opts)
            return out?.width ?? 0
        }
    }

    @Test("Benchmark ClipboardPinContentReader HTML stripping")
    @MainActor
    func benchmarkClipboardHTML() throws {
        let block = """
        <div class="card"><h2>Heading &amp; Title</h2><p>Hello <strong>world</strong> &lt;code&gt; &quot;quoted&quot; &#39;single&#39; &#x2014; &nbsp;end.</p><script>var x = 1 < 2 && 3 > 1;</script><style>.card { color: red; }</style><ul><li>Item 1</li><li>Item 2<br/>Line 2</li></ul></div>
        """
        let bigHTML = String(repeating: block, count: 200) // ~56 KB
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("CapsoBenchHTML.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString(bigHTML, forType: .html)

        measureBench("ClipboardPinContentReader.htmlText(56KB)", iterations: 40, warmup: 3) {
            let res = ClipboardPinContentReader.htmlText(from: pasteboard)
            return res?.utf8.count ?? 0
        }

        let advHTML = "<p>\(String(repeating: "&", count: 50_000));</p>"
        let advPB = NSPasteboard(name: NSPasteboard.Name("CapsoBenchHTMLAdv.\(UUID().uuidString)"))
        advPB.clearContents()
        advPB.setString(advHTML, forType: .html)
        measureBench("ClipboardPinContentReader.htmlText(50k &)", iterations: 20, warmup: 2) {
            let res = ClipboardPinContentReader.htmlText(from: advPB)
            return res?.utf8.count ?? 0
        }
    }

    @Test("Benchmark ImageFileOpenRequest.partition and ImageFileReader.isSupported")
    func benchmarkFilePartition() {
        let exts = ["png", "JPG", "jpeg", "heic", "tiff", "gif", "mp4", "mov", "m4v", "pdf", "txt", "capso"]
        let urls: [URL] = (0..<5000).map { i in
            URL(fileURLWithPath: "/tmp/file_\(i).\(exts[i % exts.count])")
        }
        measureBench("ImageFileOpenRequest.partition(5000 URLs)", iterations: 20, warmup: 2) {
            let (imgs, vids, rem) = ImageFileOpenRequest.partition(urls: urls)
            return imgs.count &+ vids.count &+ rem.count
        }
    }

    @Test("Benchmark FrostedBackdropRenderer and ImageUtilities")
    func benchmarkImageProcessing() throws {
        let src = try makeTestImage(width: 2560, height: 1440)

        measureBench("FrostedBackdrop.renderWorking(2560x1440)", iterations: 15, warmup: 2) {
            let out = FrostedBackdropRenderer.renderWorkingImage(
                from: src,
                targetSize: CGSize(width: 2560, height: 1440),
                overshoot: 1.15,
                saturation: 1.9,
                contrast: 0.95,
                blurRadius: 120
            )
            return out?.width ?? 0
        }

        measureBench("FrostedBackdrop.render(640x360)", iterations: 15, warmup: 2) {
            let out = FrostedBackdropRenderer.render(
                from: src,
                targetSize: CGSize(width: 640, height: 360),
                overshoot: 1.15,
                saturation: 1.9,
                contrast: 0.95,
                blurRadius: 30
            )
            return out?.width ?? 0
        }

        measureBench("ImageUtilities.scaled(2560->536,high)", iterations: 20, warmup: 2) {
            let out = ImageUtilities.scaled(src, maxWidth: 536, maxHeight: 284, interpolationQuality: .high)
            return out?.width ?? 0
        }

        measureBench("ImageUtilities.scaled(2560->536,low)", iterations: 20, warmup: 2) {
            let out = ImageUtilities.scaled(src, maxWidth: 536, maxHeight: 284, interpolationQuality: .low)
            return out?.width ?? 0
        }
    }

    @Test("Benchmark QuickAccessDragFileStore.pruneStaleFiles")
    func benchmarkDragFileStorePrune() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bench-prune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let oldDate = now.addingTimeInterval(-3600)
        let store = QuickAccessDragFileStore(directory: dir, staleFileAge: 60)
        let tinyImg = try makeTestImage(width: 4, height: 4)
        for i in 0..<20 {
            _ = try store.fileURL(for: tinyImg, id: UUID(), template: "active-\(i)")
        }
        // Measure pruning 300 stale files (excluding file creation from timing)
        let clock = ContinuousClock()
        var totalSeconds = 0.0
        var totalRemoved = 0
        let runs = 5
        for run in 0..<(runs + 1) {
            for i in 0..<300 {
                let f = dir.appendingPathComponent("stale-\(i).png")
                try Data([1, 2, 3]).write(to: f)
                try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: f.path)
            }
            let start = clock.now
            let removed = try store.pruneStaleFiles(referenceDate: now)
            let elapsed = clock.now - start
            if run > 0 {
                totalSeconds += Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
                totalRemoved += removed.count
            }
        }
        blackhole(totalRemoved)
        let totalMs = totalSeconds * 1_000.0
        let perOpUs = (totalSeconds * 1_000_000.0) / Double(runs)
        let opsPerSec = Double(runs) / max(totalSeconds, 1e-12)
        print(String(
            format: "BENCH|%-42s|iters=%6d|total=%8.3f ms|per_op=%9.3f us|throughput=%12.1f ops/s",
            ("QuickAccessDragFileStore.prune(300 files)" as NSString).utf8String!,
            runs,
            totalMs,
            perOpUs,
            opsPerSec
        ))
    }

    @Test("Benchmark ToolbarItemLayout")
    func benchmarkToolbarLayout() {
        enum SampleTool: String, CaseIterable {
            case select, arrow, line, rect, ellipse, text, blur, highlight, step, crop, beautify
        }
        let layout = ToolbarItemLayout(defaultOrder: SampleTool.allCases)
        let customRaw = "crop,text,arrow,rect,select"
        measureBench("ToolbarItemLayout.order(default empty)", iterations: 50_000, warmup: 100) {
            layout.order(from: "").count
        }
        measureBench("ToolbarItemLayout.order(custom csv)", iterations: 50_000, warmup: 100) {
            layout.order(from: customRaw).count
        }
    }

    @Test("FastDateFormatting matches DateFormatter across all formats and DST boundaries")
    func fastDateFormattingParity() {
        let testDates = [
            Date(timeIntervalSince1970: 0),
            Date(timeIntervalSince1970: 1_705_348_800), // Winter
            Date(timeIntervalSince1970: 1_720_000_000), // Summer (DST)
            Date(timeIntervalSince1970: 1_767_225_599), // Year boundary
        ]
        let formats: [(ScreenshotTimestampFormat, String)] = [
            (.dateTime, "yyyy-MM-dd HH:mm"),
            (.date, "yyyy-MM-dd"),
            (.time, "HH:mm:ss"),
            (.iso8601, "yyyy-MM-dd'T'HH:mm:ssZZZZZ"),
        ]
        for (fmt, pattern) in formats {
            let df = DateFormatter()
            df.dateFormat = pattern
            df.locale = .current
            df.timeZone = .current
            for date in testDates {
                #expect(fmt.string(from: date) == df.string(from: date), "Mismatch for \(fmt) at \(date)")
            }
        }
    }

    @Test("Benchmark AppSettings codable read caching")
    func benchmarkAppSettingsCodable() {
        let suite = "capso.bench.appsettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.customCapturePresets = [
            .aspectRatio(width: 21, height: 9, name: "Ultrawide"),
            .fixedSize(width: 1440, height: 900, name: "Retina"),
        ]
        settings.hiddenBuiltinPresets = [.fixedSize(width: 512, height: 512, name: nil)]
        settings.capturePreset = .aspectRatio(width: 16, height: 9, name: nil)

        measureBench("AppSettings.capturePresetChoice(cached)", iterations: 10_000, warmup: 50) {
            let choice = settings.capturePresetChoice
            return choice.isBuiltIn ? 1 : 2
        }
    }

    @Test("Benchmark AppSettings hot primitive reads")
    func benchmarkAppSettingsPrimitives() {
        let suite = "capso.bench.appsettings.primitives.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.showMagnifier = true
        settings.recordingFPS = 60
        settings.teleprompterSpeed = 55.0
        settings.magnifierColorFormat = "rgb"
        settings.quickAccessPosition = .bottomRight

        measureBench("AppSettings.showMagnifier (Bool)", iterations: 50_000, warmup: 200) {
            settings.showMagnifier ? 1 : 0
        }
        measureBench("AppSettings.recordingFPS (Int)", iterations: 50_000, warmup: 200) {
            settings.recordingFPS
        }
        measureBench("AppSettings.teleprompterSpeed (Double)", iterations: 50_000, warmup: 200) {
            Int(settings.teleprompterSpeed)
        }
        measureBench("AppSettings.magnifierColorFormat (String)", iterations: 50_000, warmup: 200) {
            settings.magnifierColorFormat.utf8.count
        }
        measureBench("AppSettings.quickAccessPosition (Enum)", iterations: 50_000, warmup: 200) {
            settings.quickAccessPosition == .bottomRight ? 1 : 0
        }
    }

    @Test("Benchmark 5K ImageUtilities.scaled and disk thumbnailing")
    func benchmarkFiveKThumbnailing() throws {
        // Use distinct fresh 5K CGImages per iteration so CoreGraphics cannot serve
        // cached mipmaps keyed by identical CGImage pointer identity.
        let fresh5KImages = try (0..<6).map { idx in
            try makeRealisticUI5KImage(seed: idx)
        }
        let freshCount = fresh5KImages.count

        var highIdx = 0
        measureBench("ImageUtilities.scaled(5K->536,high,fresh)", iterations: freshCount - 1, warmup: 1) {
            let img = fresh5KImages[highIdx % freshCount]
            highIdx += 1
            let out = ImageUtilities.scaled(img, maxWidth: 536, maxHeight: 284, interpolationQuality: .high)
            return out?.width ?? 0
        }
        var medIdx = 0
        measureBench("ImageUtilities.scaled(5K->536,med,fresh)", iterations: freshCount - 1, warmup: 1) {
            let img = fresh5KImages[medIdx % freshCount]
            medIdx += 1
            let out = ImageUtilities.scaled(img, maxWidth: 536, maxHeight: 284, interpolationQuality: .medium)
            return out?.width ?? 0
        }
        var lowIdx = 0
        measureBench("ImageUtilities.scaled(5K->536,low,fresh)", iterations: freshCount - 1, warmup: 1) {
            let img = fresh5KImages[lowIdx % freshCount]
            lowIdx += 1
            let out = ImageUtilities.scaled(img, maxWidth: 536, maxHeight: 284, interpolationQuality: .low)
            return out?.width ?? 0
        }

        // Single-pass reference on fresh 5K images (apples-to-apples BEFORE baseline)
        let refImages = try (0..<6).map { idx in
            try makeRealisticUI5KImage(seed: 100 + idx)
        }
        var refIdx = 0
        measureBench("SinglePassCG.scaled(5K->536,high,BEFORE)", iterations: refImages.count - 1, warmup: 1) {
            let img = refImages[refIdx % refImages.count]
            refIdx += 1
            let out = singlePassHighScale(img, maxWidth: 536, maxHeight: 284)
            return out?.width ?? 0
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bench-thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src5K = fresh5KImages[0]
        let jpegURL = dir.appendingPathComponent("capture-5k.jpg")
        let jpegData = try #require(ImageUtilities.jpegData(from: src5K, quality: 0.85))
        try jpegData.write(to: jpegURL)

        let pngURL = dir.appendingPathComponent("capture-5k.png")
        let pngData = try #require(ImageUtilities.pngData(from: src5K))
        try pngData.write(to: pngURL)

        measureBench("Disk5K JPEG fullDecode+scaled (BEFORE)", iterations: 5, warmup: 1) {
            guard let full = ImageFileReader.image(at: jpegURL),
                  let thumb = ImageUtilities.scaled(full, maxWidth: 536, maxHeight: 536) else { return 0 }
            return thumb.width
        }
        measureBench("Disk5K JPEG ImageUtilities.thumbnail", iterations: 5, warmup: 1) {
            ImageUtilities.thumbnail(at: jpegURL, maxPixelSize: 536)?.width ?? 0
        }
        measureBench("Disk5K PNG fullDecode+scaled (BEFORE)", iterations: 5, warmup: 1) {
            guard let full = ImageFileReader.image(at: pngURL),
                  let thumb = ImageUtilities.scaled(full, maxWidth: 536, maxHeight: 536) else { return 0 }
            return thumb.width
        }
        measureBench("Disk5K PNG ImageUtilities.thumbnail", iterations: 5, warmup: 1) {
            ImageUtilities.thumbnail(at: pngURL, maxPixelSize: 536)?.width ?? 0
        }
    }

    @Test("Benchmark Cold-Start UserDefaults helpers and PerformanceSignpost")
    func benchmarkColdStartHelpers() {
        let suite = "capso.bench.coldstart.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "didConfigureSmartCaptureShortcuts")
        defaults.set(300, forKey: "NSInitialToolTipDelay")

        measureBench("ColdStart: dictionaryRep scan (eager)", iterations: 500, warmup: 10) {
            let count = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("KeyboardShortcuts_") }.count
            return count
        }
        measureBench("ColdStart: guarded bool check (lazy)", iterations: 500, warmup: 10) {
            defaults.bool(forKey: "didConfigureSmartCaptureShortcuts") ? 1 : 0
        }
        measureBench("ColdStart: unconditional tooltip set", iterations: 500, warmup: 10) {
            defaults.set(300, forKey: "NSInitialToolTipDelay")
            return 300
        }
        measureBench("ColdStart: guarded tooltip check", iterations: 500, warmup: 10) {
            if defaults.object(forKey: "NSInitialToolTipDelay") as? Int != 300 {
                defaults.set(300, forKey: "NSInitialToolTipDelay")
            }
            return 300
        }
        measureBench("PerformanceSignpost.withInterval(off)", iterations: 100_000, warmup: 500) {
            PerformanceSignpost.withInterval(.frameRender, name: "BenchFrame") { 1 }
        }
    }
}

private func singlePassHighScale(_ cgImage: CGImage, maxWidth: Int, maxHeight: Int) -> CGImage? {
    let scale = min(Double(maxWidth) / Double(cgImage.width), Double(maxHeight) / Double(cgImage.height), 1.0)
    guard scale < 1 else { return cgImage }
    let w = max(1, Int(Double(cgImage.width) * scale))
    let h = max(1, Int(Double(cgImage.height) * scale))
    guard let ctx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: cgImage.bitsPerComponent,
        bytesPerRow: 0,
        space: cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: cgImage.bitmapInfo.rawValue
    ) else { return nil }
    ctx.setBlendMode(.copy)
    ctx.interpolationQuality = .high
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()
}

private func makeRealisticUI5KImage(seed: Int) throws -> CGImage {
    let width = 5120
    let height = 2880
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ))
    ctx.setFillColor(CGColor(red: 0.11, green: 0.13, blue: 0.17, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for i in 0..<40 {
        let x = (i % 8) * 620 + 60
        let y = (i / 8) * 540 + 60
        let r = Double((i + seed) % 7) / 7.0
        ctx.setFillColor(CGColor(red: r, green: 0.42, blue: 0.72, alpha: 1))
        ctx.fill(CGRect(x: x, y: y, width: 560, height: 480))
    }
    return try #require(ctx.makeImage())
}
