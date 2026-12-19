// Packages/MotionKit/Tests/MotionKitTests/MotionKitTests.swift

import EditorKit
import Foundation
import Testing
@testable import MotionKit

@Suite("MotionKit")
struct MotionKitTests {
    @Test("module exposes resource bundle and bridges EditorKit HTML motion types")
    func moduleSmokeTest() {
        #expect(MotionKitInfo.moduleName == "MotionKit")
        let url = MotionKitInfo.resourceBundle.url(forResource: "placeholder", withExtension: "html")
        #expect(url != nil)
        let payload = HTMLOverlayPayload(templateID: "placeholder")
        #expect(payload.templateID == "placeholder")
    }
}
