// App/Tests/PreferencesAndCloudShareTests.swift
import Foundation
import ShareKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class PreferencesAndCloudShareTests: XCTestCase {
    private func makeViewModel(_ name: String) throws -> (PreferencesViewModel, AppSettings, String) {
        let suite = "PreferencesAndCloudShareTests.\(name).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: false)
        )
        return (viewModel, settings, suite)
    }

    func testPreferencesTabConsolidatesToExactSevenTabsWithBackwardCompatibleRouting() {
        XCTAssertEqual(
            PreferencesTab.allCases,
            [.general, .permissions, .screenshots, .recording, .deliveryAndCloud, .ocr, .shortcuts]
        )

        // Legacy static aliases
        XCTAssertEqual(PreferencesTab.quickAccess, .deliveryAndCloud)
        XCTAssertEqual(PreferencesTab.cloudShare, .deliveryAndCloud)
        XCTAssertEqual(PreferencesTab.export, .screenshots)

        // Legacy raw values map cleanly without breaking deep links or AppDelegate routing
        XCTAssertEqual(PreferencesTab(rawValue: "quickAccess"), .deliveryAndCloud)
        XCTAssertEqual(PreferencesTab(rawValue: "cloudShare"), .deliveryAndCloud)
        XCTAssertEqual(PreferencesTab(rawValue: "export"), .screenshots)
        XCTAssertEqual(PreferencesTab(rawValue: "deliveryAndCloud"), .deliveryAndCloud)
        XCTAssertEqual(PreferencesTab(rawValue: "general"), .general)
        XCTAssertEqual(PreferencesTab(rawValue: "permissions"), .permissions)
        XCTAssertEqual(PreferencesTab(rawValue: "screenshots"), .screenshots)
        XCTAssertEqual(PreferencesTab(rawValue: "recording"), .recording)
        XCTAssertEqual(PreferencesTab(rawValue: "ocr"), .ocr)
        XCTAssertEqual(PreferencesTab(rawValue: "shortcuts"), .shortcuts)
        XCTAssertNil(PreferencesTab(rawValue: "unknownTab"))
    }

    func testScreenshotFilenameTokenInsertion() {
        XCTAssertEqual(
            ScreenshotSettingsView.insertingFilenameToken("{date}", into: ""),
            "{date}"
        )
        XCTAssertEqual(
            ScreenshotSettingsView.insertingFilenameToken("{time}", into: "Capso {date}"),
            "Capso {date} {time}"
        )
        XCTAssertEqual(
            ScreenshotSettingsView.insertingFilenameToken("{random}", into: "Capso-"),
            "Capso-{random}"
        )
        XCTAssertEqual(
            ScreenshotSettingsView.insertingFilenameToken("{source}", into: "Screenshot"),
            "Screenshot{source}"
        )
    }

    func testCloudShareWizardHasThreeStepsAndPrefillsExistingNonSecretValues() throws {
        XCTAssertEqual(CloudShareWizardModel.WizardStep.allCases, [.provider, .credentials, .done])

        let (viewModel, _, suite) = try makeViewModel("prefill")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        viewModel.cloudShareProvider = ShareProvider.s3.rawValue
        viewModel.cloudShareRegion = "us-west-2"
        viewModel.cloudShareEndpoint = "https://s3.custom.example"
        viewModel.cloudShareBucket = "my-captures"
        viewModel.cloudShareURLPrefix = "https://cdn.example.com"
        viewModel.cloudSharePathPrefix = "shots"

        let model = CloudShareWizardModel(prefilling: viewModel)
        XCTAssertEqual(model.step, .provider)
        XCTAssertEqual(model.provider, .s3)
        XCTAssertEqual(model.region, "us-west-2")
        XCTAssertEqual(model.endpoint, "https://s3.custom.example")
        XCTAssertEqual(model.bucket, "my-captures")
        XCTAssertEqual(model.urlPrefix, "https://cdn.example.com")
        XCTAssertEqual(model.pathPrefix, "shots")
        // Secrets must never be prefilled in plain view-model text
        XCTAssertEqual(model.accessKey, "")
        XCTAssertEqual(model.secretKey, "")
    }

    func testCloudShareWizardScopesR2ValidationStrictlyToR2() {
        let model = CloudShareWizardModel()
        model.provider = .r2
        model.accountID = "short"
        model.blurredAccountID = true
        model.accessKey = "shortkey"
        model.blurredAccessKey = true

        XCTAssertNotNil(model.accountIDError)
        XCTAssertNotNil(model.accessKeyError)

        // Switching to S3 / COS / OSS must clear and suppress R2-only validation errors
        for nonR2 in [ShareProvider.s3, .tencentCOS, .aliyunOSS] {
            model.provider = nonR2
            model.accountID = "short"
            model.blurredAccountID = true
            model.accessKey = "shortkey"
            model.blurredAccessKey = true
            model.region = "us-east-1"
            model.bucket = "valid-bucket"
            model.secretKey = "secret"
            model.urlPrefix = "https://cdn.example.com"

            XCTAssertNil(model.accountIDError, "accountIDError leaked into \(nonR2)")
            XCTAssertNil(model.accessKeyError, "accessKeyError leaked into \(nonR2)")
            XCTAssertTrue(model.credentialsValid, "credentialsValid blocked on \(nonR2)")
            XCTAssertTrue(model.canTest, "canTest blocked on \(nonR2)")
            XCTAssertFalse(model.canSave, "canSave must wait for connection test success")

            model.testState = .success(roundTripSeconds: 0.4)
            XCTAssertTrue(model.canSave)
        }
    }
}
