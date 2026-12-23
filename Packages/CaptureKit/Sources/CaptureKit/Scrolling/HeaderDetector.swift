// Packages/CaptureKit/Sources/CaptureKit/Scrolling/HeaderDetector.swift
import CoreGraphics
import CoreVideo

/// Detects sticky/frozen headers at the top of captured frames by comparing
/// pixel rows between two consecutive frames. Rows that are identical in
/// both frames are part of a sticky header and should be excluded from stitching.
enum HeaderDetector {
    /// Maximum percentage of image height to scan for headers.
    private static let maxScanPercent = 0.20
    /// Number of columns to sample per row for comparison.
    private static let sampleColumns = 20
    /// Per-pixel difference tolerance (accounts for sub-pixel rendering differences).
    private static let tolerance: Int = 2

    /// Detect sticky header and footer heights together while copying each frame's
    /// pixel data at most once (or reusing already-fetched `CFData` buffers).
    static func detectFixedRegions(
        frame1: CGImage,
        data1: CFData? = nil,
        frame2: CGImage,
        data2: CFData? = nil
    ) -> (header: Int, footer: Int) {
        let bpp = frame1.bitsPerPixel / 8
        guard bpp >= 3,
              frame2.bitsPerPixel == frame1.bitsPerPixel,
              let resolved1 = data1 ?? frame1.dataProvider?.data,
              let resolved2 = data2 ?? frame2.dataProvider?.data,
              CFDataGetLength(resolved1) >= frame1.bytesPerRow * frame1.height,
              CFDataGetLength(resolved2) >= frame2.bytesPerRow * frame2.height,
              let ptr1 = CFDataGetBytePtr(resolved1),
              let ptr2 = CFDataGetBytePtr(resolved2) else {
            return (0, 0)
        }
        return detectFixedRegions(
            ptr1: ptr1,
            bpr1: frame1.bytesPerRow,
            ptr2: ptr2,
            bpr2: frame2.bytesPerRow,
            width: min(frame1.width, frame2.width),
            height: min(frame1.height, frame2.height),
            bpp: bpp
        )
    }

    /// Zero-copy fixed-region detection directly on two 32BGRA `CVPixelBuffer`s.
    static func detectFixedRegions(
        frame1: CVPixelBuffer,
        frame2: CVPixelBuffer
    ) -> (header: Int, footer: Int) {
        guard CVPixelBufferGetPixelFormatType(frame1) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(frame2) == kCVPixelFormatType_32BGRA else {
            return (0, 0)
        }
        guard CVPixelBufferLockBaseAddress(frame1, .readOnly) == kCVReturnSuccess else {
            return (0, 0)
        }
        defer { CVPixelBufferUnlockBaseAddress(frame1, .readOnly) }
        guard CVPixelBufferLockBaseAddress(frame2, .readOnly) == kCVReturnSuccess else {
            return (0, 0)
        }
        defer { CVPixelBufferUnlockBaseAddress(frame2, .readOnly) }

        guard let base1 = CVPixelBufferGetBaseAddress(frame1)?.assumingMemoryBound(to: UInt8.self),
              let base2 = CVPixelBufferGetBaseAddress(frame2)?.assumingMemoryBound(to: UInt8.self) else {
            return (0, 0)
        }
        return detectFixedRegions(
            ptr1: base1,
            bpr1: CVPixelBufferGetBytesPerRow(frame1),
            ptr2: base2,
            bpr2: CVPixelBufferGetBytesPerRow(frame2),
            width: min(CVPixelBufferGetWidth(frame1), CVPixelBufferGetWidth(frame2)),
            height: min(CVPixelBufferGetHeight(frame1), CVPixelBufferGetHeight(frame2)),
            bpp: 4
        )
    }

    /// Zero-copy fixed-region detection directly on raw pixel byte pointers.
    static func detectFixedRegions(
        ptr1: UnsafePointer<UInt8>,
        bpr1: Int,
        ptr2: UnsafePointer<UInt8>,
        bpr2: Int,
        width: Int,
        height: Int,
        bpp: Int = 4
    ) -> (header: Int, footer: Int) {
        guard bpp >= 3, width > 0, height > 0, bpr1 >= width * bpp, bpr2 >= width * bpp else {
            return (0, 0)
        }
        let header = unchangedRowCount(
            ptr1: ptr1, bpr1: bpr1,
            ptr2: ptr2, bpr2: bpr2,
            width: width, height: height, bpp: bpp,
            fromBottom: false
        )
        let footer = unchangedRowCount(
            ptr1: ptr1, bpr1: bpr1,
            ptr2: ptr2, bpr2: bpr2,
            width: width, height: height, bpp: bpp,
            fromBottom: true
        )
        return (header, footer)
    }

    private static func unchangedRowCount(
        ptr1: UnsafePointer<UInt8>,
        bpr1: Int,
        ptr2: UnsafePointer<UInt8>,
        bpr2: Int,
        width: Int,
        height: Int,
        bpp: Int,
        fromBottom: Bool
    ) -> Int {
        let maxScanRows = Int(Double(height) * maxScanPercent)
        guard width > sampleColumns, maxScanRows > 0 else { return 0 }

        let colStep = max(1, width / sampleColumns)
        var headerHeight = 0

        for scanned in 0..<maxScanRows {
            let row = fromBottom ? height - 1 - scanned : scanned
            var rowMatches = true
            var col = 0
            while col < width {
                let offset1 = row * bpr1 + col * bpp
                let offset2 = row * bpr2 + col * bpp

                let dr = abs(Int(ptr1[offset1]) - Int(ptr2[offset2]))
                let dg = abs(Int(ptr1[offset1 + 1]) - Int(ptr2[offset2 + 1]))
                let db = abs(Int(ptr1[offset1 + 2]) - Int(ptr2[offset2 + 2]))

                if dr > tolerance || dg > tolerance || db > tolerance {
                    rowMatches = false
                    break
                }
                col += colStep
            }

            if rowMatches {
                headerHeight = scanned + 1
            } else {
                break
            }
        }

        return headerHeight
    }
}
