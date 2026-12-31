import Foundation

/// Version 1 consumes normalized, mono 48 kHz samples in arbitrary chunks.
/// Keep the two previous filter values across both chunk and frame boundaries.
public struct PauseDetector {
    public static let version = 1
    public static let sampleRate = 48_000
    private static let frameSize = sampleRate / 100

    private var broadband: [Float] = []
    private var high: [Float] = []
    private var energy = 0.0
    private var highEnergy = 0.0
    private var count = 0
    private var previous: Double?
    private var previousDifference = 0.0

    public init() {}

    public mutating func append(_ samples: UnsafeBufferPointer<Float>) {
        for sample in samples {
            let value = Double(sample) * 32768
            let first = value - (previous ?? value)
            let second = first - previousDifference
            previous = value
            previousDifference = first
            energy += value * value
            highEnergy += second * second
            count += 1
            if count == Self.frameSize {
                broadband.append(Float(10 * log10(energy / Double(count) + 1)))
                high.append(Float(10 * log10(highEnergy / Double(count) + 1)))
                energy = 0
                highEnergy = 0
                count = 0
            }
        }
    }

    public func pauses() throws -> [TrimRegion.TimeRange] {
        guard broadband.count >= 15 else { return [] }
        let levels = broadband.filter { $0 > 0 }.sorted()
        let floor = Self.percentile(levels, 0.08)
        let dynamic = Self.percentile(levels, 0.85) - floor >= 12
        let highFloor = dynamic ? Self.percentile(high.indices.compactMap {
            broadband[$0] > 0 ? high[$0] : nil
        }.sorted(), 0.08) : 0
        var result: [TrimRegion.TimeRange] = []
        var start = 0
        var local: [Float] = []
        var localHigh: [Float] = []
        for i in stride(from: 0, to: broadband.count, by: 25) {
            try Task.checkCancellation()
            var threshold: Float = 0
            var highThreshold: Float = 0
            if dynamic {
                local.removeAll(keepingCapacity: true)
                localHigh.removeAll(keepingCapacity: true)
                for j in max(0, i - 400)..<min(broadband.count, i + 400) where broadband[j] > 0 {
                    local.append(broadband[j])
                    localHigh.append(high[j])
                }
                threshold = Self.threshold(&local, floor: floor)
                highThreshold = Self.threshold(&localHigh, floor: highFloor)
            }
            for j in i..<min(i + 25, broadband.count) {
                if broadband[j] == 0 || (broadband[j] < threshold && high[j] < highThreshold) { continue }
                if j - start >= 15 { result.append(.init(start: Double(start) / 100, end: Double(j) / 100)) }
                start = j + 1
            }
        }
        if broadband.count - start >= 15 {
            result.append(.init(start: Double(start) / 100, end: Double(broadband.count) / 100))
        }
        return result
    }

    private static func threshold(_ values: inout [Float], floor: Float) -> Float {
        values.sort()
        return floor + 0.35 * max(12, percentile(values, 0.85) - floor)
    }

    private static func percentile(_ sorted: [Float], _ fraction: Double) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let position = Double(sorted.count - 1) * fraction
        let index = Int(position)
        let lower = sorted[index]
        let upper = sorted[min(index + 1, sorted.count - 1)]
        return lower + Float(position - Double(index)) * (upper - lower)
    }
}
