import AppKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class QuickAccessSettingsLayoutTests: XCTestCase {
    func testPickersFitNarrowSettingsContentAndCardSizeUpdates() throws {
        let suiteName = "QuickAccessSettingsLayoutTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager()
        )
        let hostingView = NSHostingView(rootView: DeliveryAndCloudSettingsView(viewModel: viewModel))
        hostingView.frame = NSRect(x: 0, y: 0, width: 443, height: 600)
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        let positionPicker = try XCTUnwrap(
            firstSubview(of: NSSegmentedControl.self, in: hostingView) { $0.segmentCount == 3 }
        )
        let pickerFrame = hostingView.convert(positionPicker.bounds, from: positionPicker)

        XCTAssertGreaterThanOrEqual(pickerFrame.minX, hostingView.bounds.minX)
        XCTAssertLessThanOrEqual(
            pickerFrame.maxX,
            hostingView.bounds.maxX,
            "Position picker exceeds the settings card bounds: \(pickerFrame) in \(hostingView.bounds)"
        )

        let sizePicker = try XCTUnwrap(
            firstSubview(of: NSSegmentedControl.self, in: hostingView) { $0.segmentCount == 2 }
        )
        let sizeFrame = hostingView.convert(sizePicker.bounds, from: sizePicker)
        XCTAssertGreaterThanOrEqual(sizeFrame.minX, hostingView.bounds.minX)
        XCTAssertLessThanOrEqual(sizeFrame.maxX, hostingView.bounds.maxX)
        XCTAssertEqual(sizePicker.selectedSegment, 1)
        sizePicker.selectedSegment = 0
        sizePicker.sendAction(sizePicker.action, to: sizePicker.target)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(settings.quickAccessCardSize, .small)
    }

    private func firstSubview<T: NSView>(
        of type: T.Type,
        in root: NSView,
        where predicate: (T) -> Bool
    ) -> T? {
        if let match = root as? T, predicate(match) {
            return match
        }
        for subview in root.subviews {
            if let match = firstSubview(of: type, in: subview, where: predicate) {
                return match
            }
        }
        return nil
    }
}
