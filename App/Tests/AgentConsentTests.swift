@testable import AgentKit
import AppKit
import XCTest
@testable import Capso

@MainActor
final class AgentConsentTests: XCTestCase {
    private func panel(signer: Signer?, language: String) throws -> ConsentPanel {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
        let identity = AgentIdentity(executable: "2.1.358", signer: signer, parentPID: 42)
        return ConsentPanel(name: "reported-name", identity: identity, bundle: try XCTUnwrap(Bundle(path: path)))
    }

    func testRecordingRequiresExplicitConsent() throws {
        let window = AgentWindow(id: 42, pid: 12, bundleID: "test.viewer", app: "Viewer",
                                 title: "Document", size: CGSize(width: 740, height: 480), onScreen: true)
        let panel = ConsentPanel(recording: RecordingConsent(agent: "Tester", window: window,
                                                            seconds: 120, purpose: "Show a feature"))
        defer { panel.close() }
        let stack = try XCTUnwrap(panel.contentView as? NSStackView)
        let buttons = try XCTUnwrap(stack.arrangedSubviews.last as? NSStackView)
        let choices = buttons.arrangedSubviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(choices.count, 2)
        XCTAssertEqual(choices.last?.title, String(localized: "Deny"))
        XCTAssertTrue(panel.defaultButtonCell === choices.last?.cell)
        XCTAssertTrue(panel.initialFirstResponder === choices.last)
        XCTAssertEqual(choices.last?.keyEquivalent, "\r")
        XCTAssertEqual(choices.first?.keyEquivalent, "")
        XCTAssertTrue(stack.arrangedSubviews.contains { ($0 as? NSTextField)?.stringValue.contains("Show a feature") == true })
    }

    func testChoiceNavigation() throws {
        for signer in [nil, Signer(team: "TEAM", identifier: "codex")] {
            let panel = try panel(signer: signer, language: "en")
            defer { panel.close() }
            let stack = try XCTUnwrap(panel.contentView as? NSStackView)
            let buttons = try XCTUnwrap(stack.arrangedSubviews.last as? NSStackView)
            let choices = buttons.arrangedSubviews.compactMap { $0 as? NSButton }
            stack.layoutSubtreeIfNeeded()
            XCTAssertFalse(panel.isVisible)
            XCTAssertEqual(choices.map(\.title), signer == nil
                           ? ["Deny", "Only This Session"] : ["Deny", "Only This Session", "Allow"])
            let deny = try XCTUnwrap(choices.first)
            XCTAssertTrue(panel.initialFirstResponder === deny)
            for (index, choice) in choices.enumerated() {
                let next = choices[(index + 1) % choices.count]
                XCTAssertTrue(choice.nextKeyView === next)
                XCTAssertTrue(next.previousKeyView === choice)
                XCTAssertTrue(panel.makeFirstResponder(choice))
                XCTAssertTrue(panel.defaultButtonCell === deny.cell)
                XCTAssertEqual(deny.keyEquivalent, "\r")
                // AppKit skips buttons when system keyboard navigation is off.
                if next.canBecomeKeyView {
                    panel.selectNextKeyView(nil)
                    XCTAssertTrue(panel.firstResponder === next)
                    panel.selectPreviousKeyView(nil)
                    XCTAssertTrue(panel.firstResponder === choice)
                }
            }
        }
    }

    func testUnverifiedAndUnknownClientsCannotChooseTheirSignature() throws {
        for signer in [nil, Signer(team: "TEAM", identifier: "codex")] {
            let panel = try panel(signer: signer, language: "zh-Hans")
            defer { panel.close() }
            XCTAssertTrue(panel.title.contains("自称"))
            XCTAssertTrue(panel.title.contains("reported-name"))
            let stack = try XCTUnwrap(panel.contentView as? NSStackView)
            let labels = stack.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
            XCTAssertTrue(labels.contains(signer == nil ? "未验证签名" : "开发签名：TEAM"))
            let buttons = try XCTUnwrap(stack.arrangedSubviews.last as? NSStackView)
            XCTAssertEqual(buttons.arrangedSubviews.count, signer == nil ? 2 : 3)
            XCTAssertEqual(panel.defaultButtonCell?.title, "拒绝")
            XCTAssertEqual(panel.defaultButtonCell?.keyEquivalent, "\r")
        }
    }

    func testVerifiedConsentAppearanceAndDefaultAction() throws {
        let signer = Signer(team: "Q6L2SF6YDW", identifier: "com.anthropic.claude-code", developerName: "Anthropic PBC")
        let previews: [(String, String, NSAppearance.Name)] = [
            ("light", "en", .aqua), ("dark", "en", .darkAqua), ("zh-Hans", "zh-Hans", .darkAqua)
        ]
        for (name, language, style) in previews {
            let panel = try panel(signer: signer, language: language)
            defer { panel.close() }
            let appearance = try XCTUnwrap(NSAppearance(named: style))
            panel.appearance = appearance
            let stack = try XCTUnwrap(panel.contentView as? NSStackView)
            XCTAssertTrue(panel.title.contains("Claude Code"))
            XCTAssertFalse(panel.title.contains("reported-name"))
            XCTAssertNotNil((stack.arrangedSubviews.first as? NSImageView)?.image)
            let labels = stack.arrangedSubviews.compactMap { $0 as? NSTextField }
            XCTAssertTrue(labels.contains { $0.stringValue.contains("Anthropic PBC") })
            let buttons = try XCTUnwrap(stack.arrangedSubviews.last as? NSStackView)
            XCTAssertEqual(buttons.arrangedSubviews.count, 3)
            XCTAssertEqual(panel.defaultButtonCell?.title, language == "en" ? "Deny" : "拒绝")
            XCTAssertEqual(panel.defaultButtonCell?.keyEquivalent, "\r")
            XCTAssertFalse(panel.isVisible)
            var image: Data?
            appearance.performAsCurrentDrawingAppearance {
                stack.layoutSubtreeIfNeeded()
                let bounds = stack.bounds
                for field in labels {
                    XCTAssertTrue(bounds.contains(field.frame))
                    XCTAssertGreaterThanOrEqual(field.bounds.height + 1, field.fittingSize.height)
                }
                guard let bitmap = stack.bitmapImageRepForCachingDisplay(in: bounds) else { return }
                stack.cacheDisplay(in: bounds, to: bitmap)
                let rendered = NSImage(size: bounds.size, flipped: false) { bounds in
                    NSColor.windowBackgroundColor.setFill()
                    bounds.fill()
                    return bitmap.draw(in: bounds, from: bounds, operation: .sourceOver,
                                       fraction: 1, respectFlipped: false, hints: nil)
                }
                if let tiff = rendered.tiffRepresentation {
                    image = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
                }
            }
            let attachment = XCTAttachment(data: try XCTUnwrap(image), uniformTypeIdentifier: "public.png")
            attachment.name = "Consent-\(name).png"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
