import AnnotationKit
import CoreGraphics
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class AllInOneAnnotationSizeTests: XCTestCase {
    private let keys = ["annotationShapeWidth", "annotationTextFontSize", "annotationLastTool", "annotationArrowHead"]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
        UserDefaults.standard.set(3.0, forKey: "annotationShapeWidth")
        UserDefaults.standard.set(48.0, forKey: "annotationTextFontSize")
        UserDefaults.standard.set("arrow", forKey: "annotationLastTool")
        UserDefaults.standard.removeObject(forKey: "annotationArrowHead")
    }

    override func tearDown() async throws {
        for key in keys { UserDefaults.standard.set(saved[key], forKey: key) }
    }

    private func makeSession(settings: AppSettings = AppSettings()) -> AllInOneAnnotationSession {
        let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return AllInOneAnnotationSession(sourceImage: ctx.makeImage()!, displayScale: 1, settings: settings)
    }

    private var storedShapeWidth: Double { UserDefaults.standard.double(forKey: "annotationShapeWidth") }
    private var storedFontSize: Double { UserDefaults.standard.double(forKey: "annotationTextFontSize") }

    func testSwitchingToolsKeepsBothSizes() {
        let session = makeSession()
        session.switchTool(.text)
        session.switchTool(.arrow)
        XCTAssertEqual(session.lineWidth, 3)
        XCTAssertEqual(session.textFontSize, 48)
    }

    func testSwitchingToArrowWhileEditingTextKeepsTheFontSize() {
        let session = makeSession()
        session.switchTool(.text)
        session.isEditingText = true
        session.switchTool(.arrow)
        XCTAssertEqual(session.textFontSize, 48)
        session.isEditingText = false
        XCTAssertEqual(storedFontSize, 48)
        XCTAssertEqual(storedShapeWidth, 3)
    }

    func testReeditingTextUnderSelectDoesNotChangeArrowWidth() {
        let session = makeSession()
        session.switchTool(.select)
        session.isEditingText = true
        session.textFontSize = 64
        session.isEditingText = false
        session.switchTool(.arrow)
        XCTAssertEqual(session.lineWidth, 3)
        XCTAssertEqual(storedShapeWidth, 3)
    }

    func testFontSliderUnderSelectSavesTheFontSize() {
        let session = makeSession()
        session.switchTool(.select)
        session.isEditingText = true
        session.setSliderValue(64)
        XCTAssertEqual(storedFontSize, 64)
        XCTAssertEqual(storedShapeWidth, 3)
    }

    func testFontSliderResizesTheSelectedText() throws {
        let session = makeSession()
        session.switchTool(.text)
        let text = TextObject(text: "Label", origin: .zero, boxSize: CGSize(width: 110, height: 60), fontSize: 48)
        session.document.addObject(text)
        session.setSliderValue(96)
        XCTAssertEqual(text.fontSize, 96)
        XCTAssertEqual(text.boxSize, CGSize(width: 210, height: 110))
    }

    // MARK: - Arrow style

    func testArrowHeadIsPersistedAndAppliedToTheSelectedArrow() {
        let session = makeSession()
        XCTAssertEqual(session.arrowHead, .standard)
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10), style: session.currentStyle)
        session.document.addObject(arrow)

        session.setArrowHead(.tapered)

        XCTAssertEqual(session.currentStyle.arrowHead, .tapered)
        XCTAssertEqual(arrow.style.arrowHead, .tapered)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationArrowHead"), "tapered")
        XCTAssertEqual(makeSession().arrowHead, .tapered)
    }

    func testArrowHeadStylesHaveDistinctNames() {
        XCTAssertEqual(Set(ArrowHeadStyle.allCases.map(\.localizedName)).count, ArrowHeadStyle.allCases.count)
    }

    // MARK: - Options row

    func testOptionsFollowTheCurrentTool() {
        let session = makeSession()
        session.redactionMode = .solid
        session.switchTool(.pixelate)
        XCTAssertFalse(session.showsSizeSlider)
        session.isEditingText = true
        XCTAssertTrue(session.showsSizeSlider)
        session.isEditingText = false

        let toolsWithFill = AnnotationTool.allCases.filter {
            session.switchTool($0)
            return session.showsFillToggle
        }
        XCTAssertEqual(toolsWithFill, [.rectangle, .ellipse])

        session.switchTool(.select)
        session.document.addObject(RectangleObject(rect: CGRect(x: 0, y: 0, width: 4, height: 4)))
        XCTAssertTrue(session.showsFillToggle)
    }

    func testSpotlightAndNoOpControlsAreHiddenInHUDAndStudio() {
        let session = makeSession()

        // HUD: Spotlight hides stroke width, color, and fill controls while keeping the grouped switcher subbar.
        session.switchTool(.spotlight)
        XCTAssertTrue(session.showsSubbar)
        XCTAssertFalse(session.showsSizeSlider)
        XCTAssertFalse(session.showsColorControls)
        XCTAssertFalse(session.showsFillToggle)

        // HUD: Selecting an existing Spotlight in Select mode collapses the subbar completely.
        session.switchTool(.select)
        let spotlight = SpotlightObject(rect: CGRect(x: 0, y: 0, width: 4, height: 4))
        session.document.addObject(spotlight)
        session.markChanged()
        XCTAssertFalse(session.showsSubbar)
        XCTAssertFalse(session.showsSizeSlider)
        XCTAssertFalse(session.showsColorControls)
        XCTAssertFalse(session.showsFillToggle)

        // Studio: Fill Shape only appears for fillable shapes (Rectangle / Ellipse, or Select with one selected).
        XCTAssertFalse(AnnotationToolbarChrome.showsFillToggle(for: .freehand, isFontSizeMode: false))
        XCTAssertFalse(AnnotationToolbarChrome.showsFillToggle(for: .spotlight, isFontSizeMode: false))
        XCTAssertFalse(AnnotationToolbarChrome.showsFillToggle(for: .select, isFontSizeMode: false))
        XCTAssertTrue(AnnotationToolbarChrome.showsFillToggle(for: .rectangle, isFontSizeMode: false))
        XCTAssertTrue(AnnotationToolbarChrome.showsFillToggle(for: .ellipse, isFontSizeMode: false))
        XCTAssertTrue(AnnotationToolbarChrome.showsFillToggle(
            for: .select,
            isFontSizeMode: false,
            selectedObject: RectangleObject(rect: CGRect(x: 0, y: 0, width: 4, height: 4))
        ))
        XCTAssertFalse(AnnotationToolbarChrome.showsFillToggle(
            for: .select,
            isFontSizeMode: false,
            selectedObject: spotlight
        ))

        // Studio: Spotlight hides stroke width and color controls.
        XCTAssertFalse(AnnotationToolbarChrome.showsSizeControl(
            for: .spotlight,
            isFontSizeMode: false,
            redactionMode: .pixelate
        ))
        XCTAssertFalse(AnnotationToolbarChrome.showsColorControl(
            for: .spotlight,
            isFontSizeMode: false
        ))
        XCTAssertFalse(AnnotationToolbarChrome.showsSizeControl(
            for: .select,
            isFontSizeMode: false,
            redactionMode: .pixelate,
            selectedObject: spotlight
        ))
        XCTAssertFalse(AnnotationToolbarChrome.showsColorControl(
            for: .select,
            isFontSizeMode: false,
            selectedObject: spotlight
        ))
        XCTAssertTrue(AnnotationToolbarChrome.showsColorControl(
            for: .pixelate,
            isFontSizeMode: false
        ))
    }

    // MARK: - Beautify

    private func makeSettings(autoBeautify: Bool) throws -> AppSettings {
        let suite = "AllInOneBeautify-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.autoBeautifyScreenshots = autoBeautify
        return settings
    }

    func testBeautifyStartsFromTheGlobalSettingWithoutChangingIt() throws {
        for isOn in [true, false] {
            let settings = try makeSettings(autoBeautify: isOn)
            let session = makeSession(settings: settings)
            XCTAssertEqual(session.beautifyEnabled, isOn)
            session.beautifyEnabled.toggle()
            XCTAssertEqual(settings.autoBeautifyScreenshots, isOn)
            XCTAssertEqual(makeSession(settings: settings).beautifyEnabled, isOn)
        }
    }

    func testBeautifyAppliesToCopySaveAndUploadOnly() throws {
        let session = makeSession(settings: try makeSettings(autoBeautify: true))
        for purpose in AllInOneAnnotationSession.RenderPurpose.allCases {
            let width = try XCTUnwrap(session.renderedOutputImage(for: purpose)).width
            if [.copy, .save, .upload].contains(purpose) {
                XCTAssertGreaterThan(width, 4, "\(purpose)")
            } else {
                XCTAssertEqual(width, 4, "\(purpose)")
            }
        }
        session.beautifyEnabled = false
        XCTAssertEqual(session.renderedOutputImage(for: .copy)?.width, 4)
    }
}
