import Foundation
import ShareKit
import SharedKit
import TranslationKit
import XCTest
@testable import Capso

@MainActor
final class OfflineModeTests: XCTestCase {
    private func makeSettings(_ name: String) -> (AppSettings, UserDefaults, String) {
        let suite = "OfflineModeTests.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (AppSettings(defaults: defaults), defaults, suite)
    }

    func testPreferencesViewModelRequiresRelaunchWhenToggleDiffersFromProcessPolicy() {
        let (settings, defaults, suite) = makeSettings("relaunch")
        defer { defaults.removePersistentDomain(forName: suite) }

        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: false)
        )

        XCTAssertFalse(viewModel.isOfflineModeActive)
        XCTAssertFalse(viewModel.offlineMode)
        XCTAssertFalse(viewModel.offlineModeRequiresRelaunch)

        viewModel.offlineMode = true
        XCTAssertTrue(viewModel.offlineMode)
        XCTAssertTrue(viewModel.offlineModeRequiresRelaunch)
        XCTAssertTrue(defaults.bool(forKey: NetworkPolicy.defaultsKey))

        viewModel.offlineMode = false
        XCTAssertFalse(viewModel.offlineModeRequiresRelaunch)
    }

    func testPreferencesViewModelIgnoresWritesWhenManaged() {
        let (settings, defaults, suite) = makeSettings("managed")
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: NetworkPolicy.defaultsKey)

        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: true, isManaged: true)
        )

        XCTAssertTrue(viewModel.isOfflineModeManaged)
        XCTAssertTrue(viewModel.isOfflineModeActive)
        XCTAssertTrue(viewModel.offlineMode)
        XCTAssertFalse(viewModel.offlineModeRequiresRelaunch)

        viewModel.offlineMode = false
        XCTAssertTrue(viewModel.offlineMode)
        XCTAssertTrue(defaults.bool(forKey: NetworkPolicy.defaultsKey))
    }

    func testPreferencesViewModelBlocksTranslationConnectionTestWhenOffline() async {
        let (settings, defaults, suite) = makeSettings("translationTest")
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.translationProvider = .openAICompatible

        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: true)
        )

        do {
            try await viewModel.testTranslationProviderConnection()
            XCTFail("Expected ProviderTranslationError.offline")
        } catch let error as ProviderTranslationError {
            XCTAssertEqual(error, .offline)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTranslationCoordinatorForcesAppleProviderWhenOfflineWithoutMutatingSetting() {
        let (settings, defaults, suite) = makeSettings("translationProvider")
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.translationProvider = .deepSeek

        let ocrPrewarmer = OCRPrewarmer(settings: settings)
        let offlineCoordinator = TranslationCoordinator(
            settings: settings,
            ocrPrewarmer: ocrPrewarmer,
            networkPolicy: NetworkPolicy(isOffline: true)
        )
        XCTAssertEqual(offlineCoordinator.effectiveTranslationProvider, .apple)
        XCTAssertEqual(settings.translationProvider, .deepSeek)

        let onlineCoordinator = TranslationCoordinator(
            settings: settings,
            ocrPrewarmer: ocrPrewarmer,
            networkPolicy: NetworkPolicy(isOffline: false)
        )
        XCTAssertEqual(onlineCoordinator.effectiveTranslationProvider, .deepSeek)
    }

    func testCaptureAreaAndShareInOfflineModeDoesNotOpenCloudShareSettings() {
        let (settings, defaults, suite) = makeSettings("captureShare")
        defer { defaults.removePersistentDomain(forName: suite) }

        var openedSettings = false
        let token = NotificationCenter.default.addObserver(
            forName: .openScreenshotSettings,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                openedSettings = true
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let coordinator = CaptureCoordinator(
            settings: settings,
            networkPolicy: NetworkPolicy(isOffline: true)
        )
        coordinator.captureAreaAndShare()

        XCTAssertFalse(openedSettings)
        XCTAssertFalse(coordinator.isCaptureSelectionActive)
    }

    func testHumanizeShareErrorOffline() {
        XCTAssertEqual(
            CaptureCoordinator.humanizeShareError(.offline),
            String(localized: "Cloud Share is disabled in Offline Mode.")
        )
    }

    func testCloudShareTesterFailsClosedWhenOffline() async {
        let result = await CloudShareTester.runTest(
            provider: .r2,
            urlPrefix: "https://cdn.example.com",
            bucket: "capso",
            fields: ["accountID": "acct"],
            accessKey: "AK",
            secretKey: "SK",
            networkPolicy: NetworkPolicy(isOffline: true)
        )

        switch result {
        case .success:
            XCTFail("Expected .failure(.offline)")
        case .failure(let error):
            XCTAssertEqual(error, .offline)
        }
    }
}
