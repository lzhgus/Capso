// Packages/CaptureKit/Sources/CaptureKit/Scrolling/HeaderDetector.swift
import CoreGraphics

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
        guard let resolved1 = data1 ?? frame1.dataProvider?.data,
              let resolved2 = data2 ?? frame2.dataProvider?.data,
              let ptr1 = CFDataGetBytePtr(resolved1),
              let ptr2 = CFDataGetBytePtr(resolved2) else {
            return (0, 0)
        }
        let header = unchangedRowCount(frame1: frame1, ptr1: ptr1, frame2: frame2, ptr2: ptr2, fromBottom: false)
        let footer = unchangedRowCount(frame1: frame1, ptr1: ptr1, frame2: frame2, ptr2: ptr2, fromBottom: true)
        return (header, footer)
    }

    /// Detect the sticky header height by comparing two consecutive frames.
    /// Returns the number of pixel rows at the top that are identical (frozen).
    static func detectHeaderHeight(frame1: CGImage, frame2: CGImage) -> Int {
        unchangedRowCount(frame1: frame1, frame2: frame2, fromBottom: false)
    }

    /// Number of pixel rows at the bottom that are identical (a sticky footer).
    static func detectFooterHeight(frame1: CGImage, frame2: CGImage) -> Int {
        unchangedRowCount(frame1: frame1, frame2: frame2, fromBottom: true)
    }

    private static func unchangedRowCount(frame1: CGImage, frame2: CGImage, fromBottom: Bool) -> Int {
        guard let data1 = frame1.dataProvider?.data,
              let data2 = frame2.dataProvider?.data,
              let ptr1 = CFDataGetBytePtr(data1),
              let ptr2 = CFDataGetBytePtr(data2) else { return 0 }
        return unchangedRowCount(frame1: frame1, ptr1: ptr1, frame2: frame2, ptr2: ptr2, fromBottom: fromBottom)
    }

    private static func unchangedRowCount(
        frame1: CGImage,
        ptr1: UnsafePointer<UInt8>,
        frame2: CGImage,
        ptr2: UnsafePointer<UInt8>,
        fromBottom: Bool
    ) -> Int {
        let width = min(frame1.width, frame2.width)
        let height = min(frame1.height, frame2.height)
        let maxScanRows = Int(Double(height) * maxScanPercent)
        guard width > sampleColumns, maxScanRows > 0 else { return 0 }

        let bpr1 = frame1.bytesPerRow
        let bpr2 = frame2.bytesPerRow
        let bpp = frame1.bitsPerPixel / 8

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
