// Packages/ShareKit/Sources/ShareKit/IDGenerator.swift

public enum IDGenerator {
    private static let charset: [UInt8] = Array("0123456789abcdefghijklmnopqrstuv".utf8)

    /// 7-char base32 ID. ~34B keyspace; collision probability over 1M IDs is ~14ppm.
    public static func shortID() -> String {
        // 7 base32 digits require 35 bits — a single 64-bit CSPRNG draw suffices
        // with zero modulo bias (32 is a power of 2) and zero heap allocation (7-byte inline String).
        var rng = SystemRandomNumberGenerator()
        var bits = rng.next()
        return String(unsafeUninitializedCapacity: 7) { buffer in
            for i in 0..<7 {
                buffer[i] = charset[Int(bits & 0x1F)]
                bits >>= 5
            }
            return 7
        }
    }
}
