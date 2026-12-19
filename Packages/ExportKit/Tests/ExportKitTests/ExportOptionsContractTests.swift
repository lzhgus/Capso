import Foundation
import SharedKit
import Testing
@testable import ExportKit

@Suite("ExportOptions W0 Contracts")
struct ExportOptionsContractTests {
    @Test("ExportOptions supports M4A format and codec selection with H.264 default")
    func m4aAndCodecDefaults() {
        let dest = URL(fileURLWithPath: "/tmp/out.m4a")
        let defaultOpts = ExportOptions(format: .mp4, quality: .maximum, destination: dest)
        #expect(defaultOpts.codec == .h264)

        let hevcOpts = ExportOptions(format: .mp4, quality: .social, destination: dest, codec: .hevc)
        #expect(hevcOpts.codec == .hevc)

        let m4aOpts = ExportOptions(format: .m4a, quality: .web, destination: dest)
        #expect(m4aOpts.format == .m4a)
    }
}
