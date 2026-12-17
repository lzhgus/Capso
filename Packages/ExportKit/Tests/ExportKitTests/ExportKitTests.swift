import Testing
@testable import ExportKit

@Suite("ExportKit")
struct ExportKitTests {
    @Test("ExportStage provides non-empty descriptions")
    func exportStageDescriptions() {
        let stages: [ExportStage] = [.preparing, .trimming, .compositing, .encoding, .finalizing]
        for stage in stages {
            #expect(!stage.userDescription.isEmpty)
        }
    }
}
