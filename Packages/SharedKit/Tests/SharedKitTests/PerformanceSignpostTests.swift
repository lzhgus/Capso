import Testing
@testable import SharedKit

@Suite("PerformanceSignpost")
struct PerformanceSignpostTests {
    private enum SampleError: Error, Equatable {
        case failed
    }

    @Test("All signpost categories map to valid signposters and handle begin/end/emit safely")
    func signpostCategoriesAndManualIntervals() {
        for category in PerformanceSignpost.Category.allCases {
            let handle = PerformanceSignpost.beginInterval(category, name: "UnitTestInterval")
            PerformanceSignpost.emitEvent(category, name: "UnitTestEvent")
            PerformanceSignpost.endInterval(category, name: "UnitTestInterval", handle)
        }
    }

    @Test("withInterval propagates return values and typed errors")
    func synchronousWithInterval() {
        let value = PerformanceSignpost.withInterval(.coldStart, name: "SyncSuccess") {
            42
        }
        #expect(value == 42)

        #expect(throws: SampleError.failed) {
            try PerformanceSignpost.withInterval(.capture, name: "SyncError") { () throws(SampleError) -> Int in
                throw SampleError.failed
            }
        }
    }

    @Test("withAsyncInterval propagates return values and typed errors")
    func asyncWithInterval() async {
        let value = await PerformanceSignpost.withAsyncInterval(.export, name: "AsyncSuccess") {
            await Task.yield()
            return "ok"
        }
        #expect(value == "ok")

        await #expect(throws: SampleError.failed) {
            try await PerformanceSignpost.withAsyncInterval(.frameRender, name: "AsyncError") { () async throws(SampleError) -> String in
                await Task.yield()
                throw SampleError.failed
            }
        }
    }
}
