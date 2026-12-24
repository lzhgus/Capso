// Packages/ExportKit/Sources/ExportKit/FastGIFEncoder.swift
import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import os
import SharedKit

/// Reusable per-worker scratch buffers for zero-allocation color quantization and LZW encoding.
private final class GIFWorkerScratch: @unchecked Sendable {
    static let binCount = 32_768
    static let hashSize = 16_384
    static let hashMask = hashSize - 1

    private struct BinAccum {
        var count: UInt32 = 0
        var sumR: UInt32 = 0
        var sumG: UInt32 = 0
        var sumB: UInt32 = 0
    }

    // Single cache-friendly RGB555 histogram array (cleared sparsely via `usedBins`).
    private let bins: UnsafeMutablePointer<BinAccum>
    let lut: UnsafeMutablePointer<UInt8>
    var usedBins: [UInt16]

    // Generation-stamped open-addressing LZW hash table (O(1) clear via generation bump).
    let hashKeys: UnsafeMutablePointer<UInt32>
    let hashCodes: UnsafeMutablePointer<UInt16>
    let hashGen: UnsafeMutablePointer<UInt32>
    var currentGen: UInt32 = 1

    // Indexed pixel scratch buffer resized on demand.
    var indexBuffer: [UInt8] = []

    init() {
        bins = .allocate(capacity: Self.binCount)
        bins.initialize(repeating: BinAccum(), count: Self.binCount)
        lut = .allocate(capacity: Self.binCount)
        lut.initialize(repeating: 0, count: Self.binCount)
        usedBins = []
        usedBins.reserveCapacity(4096)

        hashKeys = .allocate(capacity: Self.hashSize)
        hashKeys.initialize(repeating: 0, count: Self.hashSize)
        hashCodes = .allocate(capacity: Self.hashSize)
        hashCodes.initialize(repeating: 0, count: Self.hashSize)
        hashGen = .allocate(capacity: Self.hashSize)
        hashGen.initialize(repeating: 0, count: Self.hashSize)
    }

    deinit {
        bins.deallocate()
        lut.deallocate()
        hashKeys.deallocate()
        hashCodes.deallocate()
        hashGen.deallocate()
    }

    /// Encodes a tightly packed BGRA8 frame (`width * height * 4` bytes) into a complete
    /// GIF89a Image Descriptor + Local Color Table + LZW sub-block payload.
    func encodeFramePayload(bgra: UnsafePointer<UInt8>, width: Int, height: Int) -> [UInt8] {
        let pixelCount = width * height
        guard pixelCount > 0 else { return [] }

        if indexBuffer.count < pixelCount {
            indexBuffer = [UInt8](repeating: 0, count: pixelCount)
        }

        // 1. Build RGB555 histogram with single 32-bit pixel loads and single cache-line BinAccum updates.
        // Always scan every pixel (stride 1) so 100% of occupied bins enter `usedBins` and receive a
        // valid LUT entry; cap per-bin accumulation at 16M so UInt32 sums (<= 4.08e9) never overflow.
        usedBins.removeAll(keepingCapacity: true)
        let raw = UnsafeRawPointer(bgra)
        var idx = 0
        while idx < pixelCount {
            let px = raw.loadUnaligned(fromByteOffset: idx &* 4, as: UInt32.self)
            // Little-endian BGRA: byte0=B, byte1=G, byte2=R, byte3=A
            let b = px & 0xFF
            let g = (px >> 8) & 0xFF
            let r = (px >> 16) & 0xFF
            let bin = Int(((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3))
            let prev = bins[bin].count
            if prev == 0 {
                usedBins.append(UInt16(bin))
            }
            if prev < 16_000_000 {
                bins[bin].count = prev &+ 1
                bins[bin].sumR &+= r
                bins[bin].sumG &+= g
                bins[bin].sumB &+= b
            }
            idx &+= 1
        }

        // 2. Quantize into <= 256 palette entries and populate `lut[bin]` for all occupied bins.
        var paletteRGB = [UInt8]()
        let paletteCount: Int

        if usedBins.count <= 256 {
            // Exact fast path: every occupied RGB555 bin maps to its exact average RGB color.
            paletteCount = max(1, usedBins.count)
            paletteRGB.reserveCapacity(paletteCount * 3)
            for (palIdx, bin16) in usedBins.enumerated() {
                let bin = Int(bin16)
                let entry = bins[bin]
                let cnt = entry.count
                paletteRGB.append(UInt8(min(255, (entry.sumR &+ cnt / 2) / cnt)))
                paletteRGB.append(UInt8(min(255, (entry.sumG &+ cnt / 2) / cnt)))
                paletteRGB.append(UInt8(min(255, (entry.sumB &+ cnt / 2) / cnt)))
                lut[bin] = UInt8(palIdx)
            }
        } else {
            paletteCount = medianCut(paletteRGB: &paletteRGB)
        }

        // 3. Map every BGRA pixel to its 8-bit palette index via the 32KB LUT (single 32-bit load per pixel).
        indexBuffer.withUnsafeMutableBufferPointer { dst in
            guard let dstPtr = dst.baseAddress else { return }
            var dstIdx = 0
            while dstIdx < pixelCount {
                let px = raw.loadUnaligned(fromByteOffset: dstIdx &* 4, as: UInt32.self)
                let r5: UInt32 = (px >> 19) & 0x1F
                let g5: UInt32 = (px >> 11) & 0x1F
                let b5: UInt32 = (px >> 3) & 0x1F
                let bin = Int((r5 << 10) | (g5 << 5) | b5)
                dstPtr[dstIdx] = lut[bin]
                dstIdx &+= 1
            }
        }

        // Sparsely reset only touched histogram bins so next frame starts clean in O(usedBins).
        for bin16 in usedBins {
            bins[Int(bin16)] = BinAccum()
        }

        // 4. Choose smallest power-of-2 Local Color Table size >= max(2, paletteCount).
        var lctBits = 1
        while (1 << lctBits) < paletteCount && lctBits < 8 {
            lctBits += 1
        }
        let lctEntries = 1 << lctBits
        let lctSizeField = UInt8(lctBits - 1) // 0...7
        let minCodeSize = max(2, lctBits)

        // 5. Assemble Image Descriptor + Local Color Table + LZW data sub-blocks.
        var out: [UInt8] = []
        out.reserveCapacity(10 + lctEntries * 3 + max(256, pixelCount / 3))

        // Image Descriptor (10 bytes)
        out.append(0x2C)
        out.append(0)
        out.append(0)
        out.append(0)
        out.append(0)
        out.append(UInt8(width & 0xFF))
        out.append(UInt8((width >> 8) & 0xFF))
        out.append(UInt8(height & 0xFF))
        out.append(UInt8((height >> 8) & 0xFF))
        out.append(0x80 | lctSizeField)

        // Local Color Table
        out.append(contentsOf: paletteRGB)
        let padBytes = (lctEntries * 3) - paletteRGB.count
        if padBytes > 0 {
            out.append(contentsOf: repeatElement(UInt8(0), count: padBytes))
        }

        // LZW Minimum Code Size + Sub-blocks
        out.append(UInt8(minCodeSize))
        indexBuffer.withUnsafeBufferPointer { src in
            guard let idxPtr = src.baseAddress else { return }
            encodeLZW(indices: idxPtr, count: pixelCount, minCodeSize: minCodeSize, into: &out)
        }
        out.append(0x00) // Block terminator
        return out
    }

    private struct ColorBox {
        var start: Int
        var end: Int // exclusive index into `usedBins`
        var totalWeight: UInt64
        var rMin: UInt8
        var rMax: UInt8
        var gMin: UInt8
        var gMax: UInt8
        var bMin: UInt8
        var bMax: UInt8

        var splitAxis: Int {
            let dr = Int(rMax) - Int(rMin)
            let dg = Int(gMax) - Int(gMin)
            let db = Int(bMax) - Int(bMin)
            if dg >= dr && dg >= db { return 1 }
            if dr >= db { return 0 }
            return 2
        }

        var maxRange: Int {
            max(Int(rMax) - Int(rMin), max(Int(gMax) - Int(gMin), Int(bMax) - Int(bMin)))
        }

        var priority: UInt64 {
            let count = end - start
            guard count > 1 else { return 0 }
            let range = maxRange
            guard range > 0 else { return 0 }
            return totalWeight * UInt64(range)
        }
    }

    private func makeBox(start: Int, end: Int) -> ColorBox {
        var rMin: UInt8 = 31, rMax: UInt8 = 0
        var gMin: UInt8 = 31, gMax: UInt8 = 0
        var bMin: UInt8 = 31, bMax: UInt8 = 0
        var weight: UInt64 = 0

        for i in start..<end {
            let bin = Int(usedBins[i])
            let r = UInt8((bin >> 10) & 31)
            let g = UInt8((bin >> 5) & 31)
            let b = UInt8(bin & 31)
            if r < rMin { rMin = r }
            if r > rMax { rMax = r }
            if g < gMin { gMin = g }
            if g > gMax { gMax = g }
            if b < bMin { bMin = b }
            if b > bMax { bMax = b }
            weight &+= UInt64(bins[bin].count)
        }
        return ColorBox(
            start: start,
            end: end,
            totalWeight: weight,
            rMin: rMin, rMax: rMax,
            gMin: gMin, gMax: gMax,
            bMin: bMin, bMax: bMax
        )
    }

    private func medianCut(paletteRGB: inout [UInt8]) -> Int {
        var boxes: [ColorBox] = []
        boxes.reserveCapacity(256)
        boxes.append(makeBox(start: 0, end: usedBins.count))

        while boxes.count < 256 {
            var bestIdx = -1
            var bestPriority: UInt64 = 0
            for i in 0..<boxes.count {
                let p = boxes[i].priority
                if p > bestPriority {
                    bestPriority = p
                    bestIdx = i
                }
            }
            guard bestIdx >= 0 else { break }

            let box = boxes[bestIdx]
            let axis = box.splitAxis
            let shift = axis == 0 ? 10 : (axis == 1 ? 5 : 0)

            // Counting-sort buckets by the 5-bit coordinate along `axis` in O(boxSize + 32).
            var axisWeights = (
                UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0)
            )
            withUnsafeMutablePointer(to: &axisWeights) { tuplePtr in
                let wArr = UnsafeMutableRawPointer(tuplePtr).assumingMemoryBound(to: UInt64.self)
                for i in box.start..<box.end {
                    let bin = Int(usedBins[i])
                    let coord = (bin >> shift) & 31
                    wArr[coord] &+= UInt64(bins[bin].count)
                }
            }

            let minC = axis == 0 ? Int(box.rMin) : (axis == 1 ? Int(box.gMin) : Int(box.bMin))
            let maxC = axis == 0 ? Int(box.rMax) : (axis == 1 ? Int(box.gMax) : Int(box.bMax))
            let halfWeight = box.totalWeight / 2
            var accum: UInt64 = 0
            var splitThreshold = minC
            withUnsafePointer(to: &axisWeights) { tuplePtr in
                let wArr = UnsafeRawPointer(tuplePtr).assumingMemoryBound(to: UInt64.self)
                for c in minC..<maxC {
                    accum &+= wArr[c]
                    splitThreshold = c
                    if accum >= halfWeight { break }
                }
            }

            // In-place Hoare-style partition of `usedBins[box.start..<box.end]` by `coord <= splitThreshold`.
            var left = box.start
            var right = box.end - 1
            while left <= right {
                let coord = (Int(usedBins[left]) >> shift) & 31
                if coord <= splitThreshold {
                    left += 1
                } else {
                    usedBins.swapAt(left, right)
                    right -= 1
                }
            }

            let mid = left
            guard mid > box.start && mid < box.end else {
                // Degenerate split: stop splitting this box.
                boxes[bestIdx].rMax = boxes[bestIdx].rMin
                boxes[bestIdx].gMax = boxes[bestIdx].gMin
                boxes[bestIdx].bMax = boxes[bestIdx].bMin
                continue
            }

            boxes[bestIdx] = makeBox(start: box.start, end: mid)
            boxes.append(makeBox(start: mid, end: box.end))
        }

        paletteRGB.reserveCapacity(boxes.count * 3)
        for (colorIdx, box) in boxes.enumerated() {
            var rTotal: UInt64 = 0
            var gTotal: UInt64 = 0
            var bTotal: UInt64 = 0
            var wTotal: UInt64 = 0
            let palIdx = UInt8(colorIdx)
            for i in box.start..<box.end {
                let bin = Int(usedBins[i])
                let entry = bins[bin]
                rTotal &+= UInt64(entry.sumR)
                gTotal &+= UInt64(entry.sumG)
                bTotal &+= UInt64(entry.sumB)
                wTotal &+= UInt64(entry.count)
                lut[bin] = palIdx
            }
            if wTotal > 0 {
                paletteRGB.append(UInt8(min(255, (rTotal + wTotal / 2) / wTotal)))
                paletteRGB.append(UInt8(min(255, (gTotal + wTotal / 2) / wTotal)))
                paletteRGB.append(UInt8(min(255, (bTotal + wTotal / 2) / wTotal)))
            } else {
                paletteRGB.append(0)
                paletteRGB.append(0)
                paletteRGB.append(0)
            }
        }
        return boxes.count
    }

    private func bumpGeneration() {
        currentGen &+= 1
        if currentGen == 0 {
            hashGen.initialize(repeating: 0, count: Self.hashSize)
            currentGen = 1
        }
    }

    private func encodeLZW(
        indices: UnsafePointer<UInt8>,
        count: Int,
        minCodeSize: Int,
        into out: inout [UInt8]
    ) {
        let clearCode = 1 << minCodeSize
        let eoiCode = clearCode + 1
        let firstFreeCode = clearCode + 2

        var codeSize = minCodeSize + 1
        var maxCode = (1 << codeSize) - 1
        var nextCode = firstFreeCode

        bumpGeneration()
        var gen = currentGen

        var bitBuf: UInt64 = 0
        var bitCount = 0

        // Write GIF 255-byte sub-blocks directly into `out` without an extra heap array copy.
        var lenPos = out.count
        out.append(0)
        var subLen = 0

        @inline(__always)
        func emitCode(_ code: Int, width: Int) {
            bitBuf |= UInt64(code) << UInt64(bitCount)
            bitCount += width
            while bitCount >= 8 {
                out.append(UInt8(bitBuf & 0xFF))
                bitBuf >>= 8
                bitCount -= 8
                subLen &+= 1
                if subLen == 255 {
                    out[lenPos] = 255
                    lenPos = out.count
                    out.append(0)
                    subLen = 0
                }
            }
        }

        @inline(__always)
        func finishSubBlocks() {
            if bitCount > 0 {
                out.append(UInt8(bitBuf & 0xFF))
                subLen &+= 1
            }
            if subLen > 0 {
                out[lenPos] = UInt8(subLen)
            } else {
                out.removeLast()
            }
        }

        emitCode(clearCode, width: codeSize)
        guard count > 0 else {
            emitCode(eoiCode, width: codeSize)
            finishSubBlocks()
            return
        }

        var prefix = Int(indices[0])
        var i = 1
        while i < count {
            let k = Int(indices[i])
            let key = UInt32((prefix << 8) | k)
            var slot = Int((key &* 2654435761) >> 18) & Self.hashMask

            var found = false
            while true {
                if hashGen[slot] != gen {
                    break
                }
                if hashKeys[slot] == key {
                    prefix = Int(hashCodes[slot])
                    found = true
                    break
                }
                slot = (slot &+ 1) & Self.hashMask
            }

            if !found {
                emitCode(prefix, width: codeSize)
                if nextCode < 4096 {
                    if nextCode > maxCode {
                        codeSize += 1
                        maxCode = (1 << codeSize) - 1
                    }
                    hashGen[slot] = gen
                    hashKeys[slot] = key
                    hashCodes[slot] = UInt16(nextCode)
                    nextCode += 1
                } else {
                    emitCode(clearCode, width: codeSize)
                    bumpGeneration()
                    gen = currentGen
                    nextCode = firstFreeCode
                    codeSize = minCodeSize + 1
                    maxCode = (1 << codeSize) - 1
                }
                prefix = k
            }
            i &+= 1
        }

        emitCode(prefix, width: codeSize)
        if nextCode > maxCode && codeSize < 12 {
            codeSize += 1
        }
        emitCode(eoiCode, width: codeSize)
        finishSubBlocks()
    }
}

/// Reusable tightly packed BGRA8 frame buffer for zero-copy streaming GIF encoding.
final class GIFRawBGRAFrame: @unchecked Sendable {
    let width: Int
    let height: Int
    let byteCount: Int
    let bytes: UnsafeMutablePointer<UInt8>
    /// Tracks active owners (producer `previousFrame` + encode worker) so buffers >= 1 MB
    /// are safely recycled back to the pool without per-frame `mmap`/`munmap` + TLB shootdowns.
    private let activeOwners = OSAllocatedUnfairLock(initialState: 0)

    init?(width: Int, height: Int) {
        guard width > 0, height > 0 else { return nil }
        let (rowBytes, rOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rOverflow else { return nil }
        let (total, tOverflow) = rowBytes.multipliedReportingOverflow(by: height)
        guard !tOverflow, total > 0 else { return nil }
        self.width = width
        self.height = height
        self.byteCount = total
        self.bytes = .allocate(capacity: total)
    }

    deinit {
        bytes.deallocate()
    }

    func resetOwners(_ count: Int) {
        activeOwners.withLock { $0 = count }
    }

    func releaseOwner() -> Bool {
        activeOwners.withLock { c -> Bool in
            c -= 1
            return c == 0
        }
    }

    func equals(_ other: GIFRawBGRAFrame) -> Bool {
        guard width == other.width, height == other.height else { return false }
        return memcmp(bytes, other.bytes, byteCount) == 0
    }
}

/// Streaming, multi-core parallel GIF89a writer with identical-frame LZW caching and O(1) memory.
///
/// Frames are submitted with timestamps in monotonic order. Each unique frame is quantized and
/// LZW-compressed in parallel across a bounded worker pool while decoding continues. Consecutive
/// pixel-identical frames skip quantization and LZW completely by reusing the previous frame's
/// encoded payload. Encoded frames stream directly to disk in exact order as delays resolve.
final class StreamingGIFWriter: @unchecked Sendable {
    private enum EncodedPayload {
        case bytes([UInt8])
        case duplicateOfPrevious
    }

    private struct SharedState {
        var readyPayloads: [Int: EncodedPayload] = [:]
        var readyDelays: [Int: UInt16] = [:]
        var nextWriteIndex: Int = 0
        var lastWrittenBytes: [UInt8]?
        var writeError: Error?
        var cancelled: Bool = false
    }

    private let width: Int
    private let height: Int
    private let plan: GIFExportPlan
    private let totalSeconds: Double

    private let file: UnsafeMutablePointer<FILE>?
    private let fileBuffer: UnsafeMutablePointer<CChar>?
    private let ioQueue = DispatchQueue(label: "com.capso.exportkit.gif.io", qos: .userInitiated)
    private let encodeQueue = DispatchQueue(
        label: "com.capso.exportkit.gif.encode",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let workerGroup = DispatchGroup()
    private let workerSemaphore: DispatchSemaphore
    private let scratchPoolLock = OSAllocatedUnfairLock(initialState: [GIFWorkerScratch]())
    private let framePoolLock = OSAllocatedUnfairLock(initialState: [GIFRawBGRAFrame]())
    private let state = OSAllocatedUnfairLock(initialState: SharedState())

    private var previousFrame: GIFRawBGRAFrame?
    private var hasPendingFrame: Bool = false
    private var pendingFrameIndex: Int = 0
    private var writtenCentiseconds: Int = 0
    private(set) var emittedCount: Int = 0
    private var submittedCount: Int = 0
    private var closed: Bool = false

    convenience init(url: URL, plan: GIFExportPlan, totalSeconds: Double) throws {
        let path = url.path(percentEncoded: false)
        guard let fp = fopen(path, "wb") else {
            throw ExportError.gifCreationFailed
        }
        try self.init(file: fp, plan: plan, totalSeconds: totalSeconds, bufferSize: 64 * 1024)
    }

    init(
        file fp: UnsafeMutablePointer<FILE>,
        plan: GIFExportPlan,
        totalSeconds: Double,
        bufferSize: Int = 64 * 1024
    ) throws {
        self.width = plan.targetWidth
        self.height = plan.targetHeight
        self.plan = plan
        self.totalSeconds = totalSeconds

        let workerCount = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount))
        self.workerSemaphore = DispatchSemaphore(value: workerCount)
        self.scratchPoolLock.withLock { pool in
            pool.reserveCapacity(workerCount)
            for _ in 0..<workerCount {
                pool.append(GIFWorkerScratch())
            }
        }

        if bufferSize > 0 {
            let buf = UnsafeMutablePointer<CChar>.allocate(capacity: bufferSize)
            setvbuf(fp, buf, _IOFBF, bufferSize)
            self.fileBuffer = buf
        } else {
            setvbuf(fp, nil, _IONBF, 0)
            self.fileBuffer = nil
        }
        self.file = fp

        try writeHeader(to: fp)
    }

    deinit {
        discard()
        fileBuffer?.deallocate()
    }

    var isAtFrameLimit: Bool {
        emittedCount + (hasPendingFrame ? 1 : 0) >= plan.maxFrameCount
    }

    var bufferedPayloadCount: Int {
        state.withLock { $0.readyPayloads.count }
    }

    var bufferedDelayCount: Int {
        state.withLock { $0.readyDelays.count }
    }

    var hasWriteError: Bool {
        state.withLock { $0.writeError != nil }
    }

    /// Checks out a pooled BGRA frame buffer of `targetWidth × targetHeight` (allocating on miss).
    func dequeueFrameBuffer() -> GIFRawBGRAFrame? {
        if let reused = framePoolLock.withLock({ $0.popLast() }) {
            return reused
        }
        return GIFRawBGRAFrame(width: width, height: height)
    }

    private func recycleFrameBuffer(_ frame: GIFRawBGRAFrame) {
        framePoolLock.withLock { pool in
            if pool.count < 8 {
                pool.append(frame)
            }
        }
    }

    /// Zero-copy fast path for appending a `CVPixelBuffer` (32BGRA) directly at `pts`.
    /// When dimensions match and pixel bytes equal `previousFrame`, skips buffer copy,
    /// quantization, and LZW completely.
    @discardableResult
    func appendPixelBuffer(_ pixelBuffer: CVPixelBuffer, at pts: Double) -> Bool? {
        if state.withLock({ $0.cancelled || $0.writeError != nil }) {
            return false
        }
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstBytesPerRow = width * 4

        if srcWidth == width && srcHeight == height, let prev = previousFrame {
            let isIdentical: Bool
            if srcBytesPerRow == dstBytesPerRow {
                isIdentical = memcmp(baseAddress, prev.bytes, prev.byteCount) == 0
            } else {
                let srcPtr = baseAddress.assumingMemoryBound(to: UInt8.self)
                var match = true
                for y in 0..<height {
                    if memcmp(
                        srcPtr.advanced(by: y * srcBytesPerRow),
                        prev.bytes.advanced(by: y * dstBytesPerRow),
                        dstBytesPerRow
                    ) != 0 {
                        match = false
                        break
                    }
                }
                isIdentical = match
            }
            if isIdentical {
                return appendDuplicate(at: pts)
            }
        }

        guard let frame = dequeueFrameBuffer() else { return nil }
        if srcWidth == width && srcHeight == height {
            if srcBytesPerRow == dstBytesPerRow {
                memcpy(frame.bytes, baseAddress, frame.byteCount)
            } else {
                let srcPtr = baseAddress.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    memcpy(
                        frame.bytes.advanced(by: y * dstBytesPerRow),
                        srcPtr.advanced(by: y * srcBytesPerRow),
                        dstBytesPerRow
                    )
                }
            }
        } else {
            var srcVImage = vImage_Buffer(
                data: baseAddress,
                height: vImagePixelCount(srcHeight),
                width: vImagePixelCount(srcWidth),
                rowBytes: srcBytesPerRow
            )
            var dstVImage = vImage_Buffer(
                data: frame.bytes,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: dstBytesPerRow
            )
            let err = vImageScale_ARGB8888(
                &srcVImage,
                &dstVImage,
                nil,
                vImage_Flags(kvImageNoFlags)
            )
            guard err == kvImageNoError else {
                recycleFrameBuffer(frame)
                return nil
            }
        }
        return append(frame, at: pts)
    }

    private func appendDuplicate(at pts: Double) -> Bool {
        if state.withLock({ $0.cancelled || $0.writeError != nil }) {
            hasPendingFrame = false
            return false
        }
        if hasPendingFrame {
            flushPendingDelay(until: pts)
        }
        guard emittedCount < plan.maxFrameCount else {
            hasPendingFrame = false
            return false
        }
        let frameIdx = submittedCount
        submittedCount += 1
        pendingFrameIndex = frameIdx
        hasPendingFrame = true
        let accepted = state.withLock { s -> Bool in
            guard !s.cancelled, s.writeError == nil else { return false }
            s.readyPayloads[frameIdx] = .duplicateOfPrevious
            return true
        }
        guard accepted else {
            hasPendingFrame = false
            return false
        }
        scheduleFlush()
        return true
    }

    /// Submits a frame at `pts`. Starts parallel encoding immediately if distinct from previous frame,
    /// and resolves the previous pending frame's centisecond delay.
    @discardableResult
    func append(_ frame: GIFRawBGRAFrame, at pts: Double) -> Bool {
        if state.withLock({ $0.cancelled || $0.writeError != nil }) {
            hasPendingFrame = false
            recycleFrameBuffer(frame)
            return false
        }
        if hasPendingFrame {
            flushPendingDelay(until: pts)
        }
        guard emittedCount < plan.maxFrameCount else {
            hasPendingFrame = false
            recycleFrameBuffer(frame)
            return false
        }

        let frameIdx = submittedCount
        submittedCount += 1
        pendingFrameIndex = frameIdx
        hasPendingFrame = true

        if let prev = previousFrame, frame.equals(prev) {
            // Pixel-identical to previous frame: zero quantization & zero LZW!
            recycleFrameBuffer(frame)
            let accepted = state.withLock { s -> Bool in
                guard !s.cancelled, s.writeError == nil else { return false }
                s.readyPayloads[frameIdx] = .duplicateOfPrevious
                return true
            }
            guard accepted else {
                hasPendingFrame = false
                return false
            }
            scheduleFlush()
            return true
        }

        // Keep `frame` as the new `previousFrame` for the next duplicate check, while handing
        // it to a worker. Once BOTH the worker finishes AND a later unique frame replaces
        // `previousFrame`, the buffer is recycled into `framePoolLock` (zero mmap/munmap churn!).
        if let oldPrev = previousFrame, oldPrev.releaseOwner() {
            recycleFrameBuffer(oldPrev)
        }
        frame.resetOwners(2)
        previousFrame = frame

        workerSemaphore.wait()
        let aborted = state.withLock { $0.cancelled || $0.writeError != nil }
        if aborted {
            if frame.releaseOwner() {
                recycleFrameBuffer(frame)
            }
            hasPendingFrame = false
            workerSemaphore.signal()
            return false
        }

        workerGroup.enter()
        let w = width
        let h = height
        encodeQueue.async { [self] in
            defer {
                if frame.releaseOwner() {
                    recycleFrameBuffer(frame)
                }
                workerSemaphore.signal()
                workerGroup.leave()
            }
            if state.withLock({ $0.cancelled || $0.writeError != nil }) { return }
            let scratch = scratchPoolLock.withLock { $0.popLast() } ?? GIFWorkerScratch()
            let encoded = scratch.encodeFramePayload(bgra: frame.bytes, width: w, height: h)
            scratchPoolLock.withLock { $0.append(scratch) }
            let shouldFlush = state.withLock { s -> Bool in
                guard !s.cancelled, s.writeError == nil else { return false }
                s.readyPayloads[frameIdx] = .bytes(encoded)
                return true
            }
            if shouldFlush {
                scheduleFlush()
            }
        }
        return true
    }

    func finalize(
        cancellationFlag: BlockingCancellationFlag? = nil,
        beforeFinalize: (() -> Void)? = nil
    ) throws {
        defer { shutdownAndCloseFile() }

        if hasPendingFrame {
            flushPendingDelay(until: totalSeconds)
            hasPendingFrame = false
        }
        guard emittedCount > 0 else {
            if let ioError = state.withLock({ $0.writeError }) {
                throw ioError
            }
            throw ExportError.frameExtractionFailed
        }
        if cancellationFlag?.isCancelled == true || Task.isCancelled {
            throw ExportError.cancelled
        }

        beforeFinalize?()
        workerGroup.wait()

        if cancellationFlag?.isCancelled == true || Task.isCancelled {
            throw ExportError.cancelled
        }

        // Drain all remaining frames synchronously on `ioQueue`, write GIF trailer, and close `fp`
        // strictly on `ioQueue` so no concurrent `fwrite` can race with `fclose`.
        var ioError: Error?
        ioQueue.sync { [self] in
            drainReadyFramesOnIOQueue()
            ioError = state.withLock { $0.writeError }
            if ioError == nil, !closed, let fp = file {
                var trailer: UInt8 = 0x3B
                if fwrite(&trailer, 1, 1, fp) != 1 || fflush(fp) != 0 {
                    ioError = ExportError.gifCreationFailed
                }
            }
            closeFileOnIOQueue()
        }
        if let ioError {
            throw ioError
        }
    }

    func discard() {
        shutdownAndCloseFile()
        if let prev = previousFrame, prev.releaseOwner() {
            recycleFrameBuffer(prev)
        }
        previousFrame = nil
        hasPendingFrame = false
    }

    /// Cancels workers, waits until all worker tasks have exited (so no further `scheduleFlush()`
    /// can be enqueued), then closes `FILE*` strictly on `ioQueue`.
    private func shutdownAndCloseFile() {
        state.withLock { s in
            s.cancelled = true
            s.readyPayloads.removeAll()
            s.readyDelays.removeAll()
        }
        workerGroup.wait()
        ioQueue.sync { [self] in
            closeFileOnIOQueue()
        }
    }

    private func closeFileOnIOQueue() {
        guard !closed else { return }
        closed = true
        if let fp = file {
            fclose(fp)
        }
    }

    private func flushPendingDelay(until endSeconds: Double) {
        guard emittedCount < plan.maxFrameCount else { return }
        let targetCentiseconds = Int((endSeconds * 100.0).rounded())
        let delayCentiseconds = max(2, targetCentiseconds - writtenCentiseconds)
        let clampedDelay = UInt16(min(Int(UInt16.max), delayCentiseconds))
        let idx = pendingFrameIndex
        writtenCentiseconds += delayCentiseconds
        emittedCount += 1
        let shouldFlush = state.withLock { s -> Bool in
            guard !s.cancelled, s.writeError == nil else { return false }
            s.readyDelays[idx] = clampedDelay
            return true
        }
        if shouldFlush {
            scheduleFlush()
        }
    }

    private func scheduleFlush() {
        ioQueue.async { [self] in
            drainReadyFramesOnIOQueue()
        }
    }

    private func drainReadyFramesOnIOQueue() {
        guard !closed, let fp = file else { return }
        while true {
            let next: (delay: UInt16, bytes: [UInt8])? = state.withLock { s in
                guard !s.cancelled, s.writeError == nil else { return nil }
                let idx = s.nextWriteIndex
                guard let delay = s.readyDelays[idx], let payload = s.readyPayloads[idx] else {
                    return nil
                }
                let frameBytes: [UInt8]
                switch payload {
                case .bytes(let b):
                    frameBytes = b
                    s.lastWrittenBytes = b
                case .duplicateOfPrevious:
                    guard let prev = s.lastWrittenBytes else { return nil }
                    frameBytes = prev
                }
                s.readyDelays.removeValue(forKey: idx)
                s.readyPayloads.removeValue(forKey: idx)
                s.nextWriteIndex += 1
                return (delay, frameBytes)
            }
            guard let item = next else { return }

            var gce: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
                0x21, 0xF9, 0x04, 0x00,
                UInt8(item.delay & 0xFF),
                UInt8((item.delay >> 8) & 0xFF),
                0x00, 0x00
            )
            let gceOK = withUnsafeBytes(of: &gce) { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return fwrite(base, 1, 8, fp) == 8
            }
            let bodyOK = item.bytes.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return fwrite(base, 1, raw.count, fp) == raw.count
            }
            if !gceOK || !bodyOK {
                state.withLock { s in
                    s.writeError = ExportError.gifCreationFailed
                    s.readyPayloads.removeAll()
                    s.readyDelays.removeAll()
                }
                return
            }
        }
    }

    private func writeHeader(to fp: UnsafeMutablePointer<FILE>) throws {
        // GIF89a + Logical Screen Descriptor (no global color table) + NETSCAPE2.0 infinite loop
        let header: [UInt8] = [
            0x47, 0x49, 0x46, 0x38, 0x39, 0x61, // "GIF89a"
            UInt8(width & 0xFF), UInt8((width >> 8) & 0xFF),
            UInt8(height & 0xFF), UInt8((height >> 8) & 0xFF),
            0x70, // packed: 8-bit color resolution, no GCT
            0x00, // background color index
            0x00, // pixel aspect ratio
            // NETSCAPE2.0 Application Extension (loopCount = 0)
            0x21, 0xFF, 0x0B,
            0x4E, 0x45, 0x54, 0x53, 0x43, 0x41, 0x50, 0x45, 0x32, 0x2E, 0x30,
            0x03, 0x01, 0x00, 0x00, 0x00,
        ]
        let written = header.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return fwrite(base, 1, raw.count, fp)
        }
        guard written == header.count else {
            throw ExportError.gifCreationFailed
        }
    }
}
