// App/Tests/PreferencesAndCloudShareTests.swift
import AppKit
import Carbon.HIToolbox
import Foundation
import KeyboardShortcuts
import ShareKit
import SharedKit
import SwiftUI
import Synchronization
import TranslationKit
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

    func testCloudShareWizardTrimsAccessAndSecretKeysWhenTestingAndSaving() async throws {
        let (viewModel, _, suite) = try makeViewModel("trimKeys")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let savedCredentials = Mutex<(provider: ShareProvider, accessKey: String, secretKey: String)?>(nil)
        let store = CloudShareCredentialStore(
            hasCredentials: { _ in false },
            load: { _ in nil },
            save: { provider, accessKey, secretKey in
                savedCredentials.withLock { $0 = (provider, accessKey, secretKey) }
            }
        )

        var testedCredentials: (accessKey: String, secretKey: String)?
        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, accessKey, secretKey, _ in
                testedCredentials = (accessKey, secretKey)
                return .success(0.12)
            }
        )
        model.provider = .s3
        model.region = " us-west-2 "
        model.bucket = " my-bucket "
        model.accessKey = "  AKIAEXAMPLE123\n"
        model.secretKey = "\tsecret-value-456  \n"
        model.urlPrefix = "https://cdn.example.com/"

        XCTAssertTrue(model.credentialsValid)
        await model.runConnectionTest()
        XCTAssertEqual(testedCredentials?.accessKey, "AKIAEXAMPLE123")
        XCTAssertEqual(testedCredentials?.secretKey, "secret-value-456")

        var refreshed = false
        XCTAssertTrue(model.save(to: viewModel, refreshCoordinator: { refreshed = true }))
        XCTAssertTrue(refreshed)
        let saved = savedCredentials.withLock { $0 }
        XCTAssertEqual(saved?.provider, .s3)
        XCTAssertEqual(saved?.accessKey, "AKIAEXAMPLE123")
        XCTAssertEqual(saved?.secretKey, "secret-value-456")
        XCTAssertEqual(viewModel.cloudShareRegion, "us-west-2")
        XCTAssertEqual(viewModel.cloudShareBucket, "my-bucket")
        XCTAssertEqual(viewModel.cloudShareURLPrefix, "https://cdn.example.com")
        XCTAssertEqual(model.step, .done)
    }

    func testCloudShareWizardForwardsInjectedNetworkPolicyToConnectionTest() async throws {
        let suite = "PreferencesAndCloudShareTests.offlinePolicy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        let offlineViewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: true)
        )

        let model = CloudShareWizardModel(
            prefilling: offlineViewModel,
            credentialStore: CloudShareCredentialStore(
                hasCredentials: { _ in false },
                load: { _ in nil },
                save: { _, _, _ in }
            )
        )
        model.provider = .s3
        model.region = "us-east-1"
        model.bucket = "offline-bucket"
        model.accessKey = "AKIAOFFLINE"
        model.secretKey = "secret"
        model.urlPrefix = "https://cdn.example.com"

        XCTAssertTrue(model.networkPolicy.isOffline)
        await model.runConnectionTest()
        XCTAssertEqual(model.testState, .failure(.offline))
    }

    func testCloudShareWizardReconfigureReusesStoredKeychainCredentialsWithoutExposingSecrets() async throws {
        let (viewModel, _, suite) = try makeViewModel("reconfigureReuse")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        viewModel.cloudShareProvider = ShareProvider.s3.rawValue
        viewModel.cloudShareRegion = "us-west-2"
        viewModel.cloudShareBucket = "old-bucket"
        viewModel.cloudShareURLPrefix = "https://old.example.com"

        let saveCallCount = Mutex(0)
        let loadCallCount = Mutex(0)
        let store = CloudShareCredentialStore(
            hasCredentials: { $0 == .s3 },
            load: { provider in
                loadCallCount.withLock { $0 += 1 }
                guard provider == .s3 else { return nil }
                return ("AKIASTORED", "stored-secret")
            },
            save: { _, _, _ in
                saveCallCount.withLock { $0 += 1 }
            }
        )

        var testedCredentials: (accessKey: String, secretKey: String)?
        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, accessKey, secretKey, _ in
                testedCredentials = (accessKey, secretKey)
                return .success(0.15)
            }
        )

        XCTAssertTrue(model.hasStoredCredentials)
        XCTAssertTrue(model.isUsingStoredCredentials)
        // Plaintext secrets must never populate UI text fields.
        XCTAssertEqual(model.accessKey, "")
        XCTAssertEqual(model.secretKey, "")
        XCTAssertTrue(model.credentialsValid)
        XCTAssertTrue(model.canTest)

        // Updating only non-secret fields (Bucket + Public URL) works without re-entering keys.
        model.bucket = "new-bucket"
        model.urlPrefix = "https://cdn.example.com"

        // Partial credential entry (only one key filled) must not be valid.
        model.accessKey = "AKIANEWONLY"
        XCTAssertFalse(model.isUsingStoredCredentials)
        XCTAssertFalse(model.credentialsValid)
        model.accessKey = ""
        XCTAssertTrue(model.isUsingStoredCredentials)
        XCTAssertTrue(model.credentialsValid)

        await model.runConnectionTest()
        XCTAssertEqual(loadCallCount.withLock { $0 }, 1)
        XCTAssertEqual(testedCredentials?.accessKey, "AKIASTORED")
        XCTAssertEqual(testedCredentials?.secretKey, "stored-secret")
        XCTAssertTrue(model.canSave)

        XCTAssertTrue(model.save(to: viewModel, refreshCoordinator: {}))
        XCTAssertEqual(saveCallCount.withLock { $0 }, 0, "Existing Keychain entries must be preserved untouched")
        XCTAssertEqual(viewModel.cloudShareBucket, "new-bucket")
        XCTAssertEqual(viewModel.cloudShareURLPrefix, "https://cdn.example.com")

        // Switching to a different provider clears `hasStoredCredentials`.
        let switchedModel = CloudShareWizardModel(prefilling: viewModel, credentialStore: store)
        XCTAssertTrue(switchedModel.hasStoredCredentials)
        switchedModel.provider = .r2
        XCTAssertFalse(switchedModel.hasStoredCredentials)
        XCTAssertFalse(switchedModel.credentialsValid)
    }

    // MARK: - P0-3: Denied permissions map to Open Settings

    func testDeniedCameraMicrophoneSpeechOpenSettingsViaPreferencesViewModel() async throws {
        let suite = "PreferencesAndCloudShareTests.deniedPermissions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let openedURLs = Mutex<[URL]>([])
        let permissionManager = PermissionManager(
            client: PermissionSystemClient(
                cameraStatus: { .denied },
                microphoneStatus: { .restricted },
                speechRecognitionStatus: { .denied },
                openSettingsURL: { url in openedURLs.withLock { $0.append(url) } }
            )
        )
        let viewModel = PreferencesViewModel(
            settings: AppSettings(defaults: defaults),
            permissionManager: permissionManager,
            networkPolicy: NetworkPolicy(isOffline: false)
        )

        await viewModel.requestPermission(.camera)
        await viewModel.requestPermission(.microphone)
        await viewModel.requestPermission(.speechRecognition)

        XCTAssertEqual(viewModel.permissionStatus(for: .camera), .denied)
        XCTAssertEqual(viewModel.permissionStatus(for: .microphone), .restricted)
        XCTAssertEqual(viewModel.permissionStatus(for: .speechRecognition), .denied)
        XCTAssertEqual(PermissionSettingsView.actionIcon(for: .camera, status: .denied), "gearshape")
        XCTAssertEqual(PermissionSettingsView.actionIcon(for: .microphone, status: .restricted), "gearshape")
        XCTAssertEqual(PermissionSettingsView.actionIcon(for: .speechRecognition, status: .denied), "gearshape")
        XCTAssertEqual(PermissionSettingsView.actionIcon(for: .camera, status: .notDetermined), "hand.tap")
        XCTAssertEqual(openedURLs.withLock { $0 }, [
            PermissionKind.camera.settingsURL,
            PermissionKind.microphone.settingsURL,
            PermissionKind.speechRecognition.settingsURL,
        ])
    }

    // MARK: - P2-3: Custom capture preset dimension validation

    func testCustomCapturePresetDimensionValidationRejectsZeroAndNegativeValues() {
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "0", heightText: "9"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "16", heightText: "0"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "-16", heightText: "9"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "16", heightText: "-9"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "", heightText: "9"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "abc", heightText: "9"))

        let valid = ScreenshotSettingsView.validatedPresetDimensions(widthText: " 16 ", heightText: " 9 ")
        XCTAssertEqual(valid?.width, 16)
        XCTAssertEqual(valid?.height, 9)
    }

    // MARK: - P1-5: Cloud Share Wizard Step 2 Return binding, saveError separation, re-entrancy, cancel, discard guard

    func testCloudShareWizardStep2ReturnActionSaveErrorReentrancyAndDiscardGuard() async throws {
        struct MockKeychainError: LocalizedError {
            var errorDescription: String? { "Keychain locked" }
        }

        let (viewModel, _, suite) = try makeViewModel("wizardStep2UX")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let shouldFailSave = Mutex(true)
        let saveAttempts = Mutex(0)
        var reentrantSaveResult: Bool?

        var modelRef: CloudShareWizardModel?
        let store = CloudShareCredentialStore(
            hasCredentials: { _ in false },
            load: { _ in nil },
            save: { _, _, _ in
                saveAttempts.withLock { $0 += 1 }
                if shouldFailSave.withLock({ $0 }) {
                    throw MockKeychainError()
                }
            }
        )

        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { _, _, _, _, _, _, _ in
                .success(0.25)
            }
        )
        modelRef = model

        // Step 1: no discard confirmation; Step 2 with empty unmodified form: no discard confirmation.
        XCTAssertFalse(model.shouldConfirmDiscardOnClose)
        model.goNext()
        XCTAssertEqual(model.step, .credentials)
        XCTAssertFalse(model.shouldConfirmDiscardOnClose)
        XCTAssertEqual(model.credentialsReturnAction, .none)

        // Filling credentials triggers unsaved edits guard and binds Return to Test Connection (NOT Save & Finish).
        model.provider = .s3
        model.region = "us-east-1"
        model.bucket = "valid-bucket"
        model.accessKey = "AKIATEST123"
        model.secretKey = "secret-value"
        model.urlPrefix = "https://cdn.example.com"

        XCTAssertTrue(model.shouldConfirmDiscardOnClose)
        XCTAssertEqual(model.credentialsReturnAction, .testConnection)
        XCTAssertFalse(model.canSave)

        // While validating, Return is unbound.
        model.testState = .validating(phase: "Uploading…")
        XCTAssertEqual(model.credentialsReturnAction, .none)

        // After connection test succeeds, Return binds to Save & Finish.
        await model.runConnectionTest()
        XCTAssertEqual(model.testState, .success(roundTripSeconds: 0.25))
        XCTAssertEqual(model.credentialsReturnAction, .saveAndFinish)

        // Keychain write failure sets saveError WITHOUT invalidating passing testState!
        XCTAssertFalse(model.save(to: viewModel, refreshCoordinator: {}))
        XCTAssertNotNil(model.saveError)
        XCTAssertEqual(model.testState, .success(roundTripSeconds: 0.25))
        XCTAssertTrue(model.canSave, "User must be able to retry Save without re-running network test")
        XCTAssertEqual(model.step, .credentials)

        // Retrying Save succeeds and rejects re-entrant calls while saving is in progress.
        shouldFailSave.withLock { $0 = false }
        let saved = model.save(to: viewModel) {
            reentrantSaveResult = modelRef?.save(to: viewModel, refreshCoordinator: {})
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(reentrantSaveResult, false, "Re-entrant Save during active save must be rejected")
        XCTAssertNil(model.saveError)
        XCTAssertEqual(saveAttempts.withLock { $0 }, 2)
        XCTAssertEqual(model.step, .done)
        XCTAssertFalse(model.shouldConfirmDiscardOnClose)
        XCTAssertFalse(model.canSave, "Already-completed wizard must not save a second time")
    }

    func testCloudShareWizardCancelConnectionTestStopsInFlightValidation() async throws {
        let (viewModel, _, suite) = try makeViewModel("wizardCancelTest")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var continuationToResume: CheckedContinuation<Result<TimeInterval, ShareError>, Never>?
        var testerEnteredContinuation: CheckedContinuation<Void, Never>?
        var testerEntered = false
        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: CloudShareCredentialStore(
                hasCredentials: { _ in false },
                load: { _ in nil },
                save: { _, _, _ in }
            ),
            connectionTester: { _, _, _, _, _, _, _ in
                await withCheckedContinuation { continuation in
                    continuationToResume = continuation
                    testerEntered = true
                    testerEnteredContinuation?.resume()
                    testerEnteredContinuation = nil
                }
            }
        )
        model.provider = .s3
        model.region = "us-east-1"
        model.bucket = "cancel-bucket"
        model.accessKey = "AKIACANCEL"
        model.secretKey = "secret"
        model.urlPrefix = "https://cdn.example.com"

        model.startConnectionTest()
        let inFlightTask = try XCTUnwrap(model.testTask)
        if !testerEntered {
            await withCheckedContinuation { continuation in
                testerEnteredContinuation = continuation
            }
        }
        if case .validating = model.testState {
            // expected
        } else {
            XCTFail("Expected .validating state while test is in flight, got \(model.testState)")
        }

        model.cancelConnectionTest()
        XCTAssertEqual(model.testState, .idle)
        XCTAssertEqual(model.credentialsReturnAction, .testConnection)

        // Late completion from cancelled test must not overwrite idle state.
        continuationToResume?.resume(returning: .success(1.0))
        await inFlightTask.value
        XCTAssertEqual(model.testState, .idle)
    }

    func testCloudShareWizardRunConnectionTestValidatesImmediatelyAndFreezesInputsBeforeKeychainAwait() async throws {
        let (viewModel, _, suite) = try makeViewModel("freezeBeforeAwait")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        viewModel.cloudShareProvider = ShareProvider.s3.rawValue
        viewModel.cloudShareRegion = "us-west-2"
        viewModel.cloudShareEndpoint = "https://s3.initial.example"
        viewModel.cloudShareBucket = "initial-bucket"
        viewModel.cloudShareURLPrefix = "https://initial.example.com"
        viewModel.cloudSharePathPrefix = "initial-path"

        let (loadStartedStream, loadStartedContinuation) = AsyncStream<Void>.makeStream()
        let releaseLoad = DispatchSemaphore(value: 0)
        let store = CloudShareCredentialStore(
            hasCredentials: { $0 == .s3 },
            load: { provider in
                loadStartedContinuation.yield()
                loadStartedContinuation.finish()
                releaseLoad.wait()
                guard provider == .s3 else { return nil }
                return ("AKIAFROZEN", "frozen-secret")
            },
            save: { _, _, _ in }
        )

        struct CapturedTestCall: Equatable {
            let provider: ShareProvider
            let urlPrefix: String
            let bucket: String
            let fields: [String: String]
            let accessKey: String
            let secretKey: String
        }
        var capturedCall: CapturedTestCall?

        let model = CloudShareWizardModel(
            prefilling: viewModel,
            credentialStore: store,
            connectionTester: { provider, urlPrefix, bucket, fields, accessKey, secretKey, _ in
                capturedCall = CapturedTestCall(
                    provider: provider,
                    urlPrefix: urlPrefix,
                    bucket: bucket,
                    fields: fields,
                    accessKey: accessKey,
                    secretKey: secretKey
                )
                return .success(0.18)
            }
        )

        // Start from a prior passing test so we verify both `canTest` and `canSave`
        // flip to false synchronously before Keychain finishes loading.
        model.testState = .success(roundTripSeconds: 0.1)
        XCTAssertTrue(model.canSave)
        XCTAssertTrue(model.canTest)

        let runTask = Task { @MainActor in
            await model.runConnectionTest()
        }
        defer { releaseLoad.signal() }

        var iterator = loadStartedStream.makeAsyncIterator()
        _ = await iterator.next()

        if case .validating = model.testState {
            // expected
        } else {
            XCTFail("Expected .validating while awaiting Keychain, got \(model.testState)")
        }
        XCTAssertFalse(model.canTest)
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.save(to: viewModel, refreshCoordinator: {}))

        // Mutate form fields while Keychain load is suspended; the in-flight test
        // must execute against the frozen pre-await snapshot.
        model.urlPrefix = "https://mutated.example.com"
        model.bucket = "mutated-bucket"
        model.region = "eu-central-1"
        model.endpoint = "https://s3.mutated.example"
        model.pathPrefix = "mutated-path"

        releaseLoad.signal()
        await runTask.value

        XCTAssertEqual(model.testState, .success(roundTripSeconds: 0.18))
        XCTAssertEqual(
            capturedCall,
            CapturedTestCall(
                provider: .s3,
                urlPrefix: "https://initial.example.com",
                bucket: "initial-bucket",
                fields: [
                    "region": "us-west-2",
                    "endpoint": "https://s3.initial.example",
                    "pathPrefix": "initial-path",
                ],
                accessKey: "AKIAFROZEN",
                secretKey: "frozen-secret"
            )
        )
    }

    func testCloudShareWizardProviderSwitchAwayAndBackPreservesStoredCredentials() throws {
        let (viewModel, _, suite) = try makeViewModel("providerSwitchRoundTrip")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        viewModel.cloudShareProvider = ShareProvider.s3.rawValue
        viewModel.cloudShareRegion = "us-west-2"
        viewModel.cloudShareBucket = "existing-bucket"
        viewModel.cloudShareURLPrefix = "https://cdn.example.com"

        let store = CloudShareCredentialStore(
            hasCredentials: { $0 == .s3 },
            load: { provider in
                provider == .s3 ? ("AKIASTORED", "stored-secret") : nil
            },
            save: { _, _, _ in }
        )

        let model = CloudShareWizardModel(prefilling: viewModel, credentialStore: store)
        XCTAssertEqual(model.provider, .s3)
        XCTAssertTrue(model.hasStoredCredentials)
        XCTAssertTrue(model.isUsingStoredCredentials)
        XCTAssertTrue(model.credentialsValid)

        // Switching away to an unconfigured provider clears stored-credential state.
        model.provider = .r2
        XCTAssertFalse(model.hasStoredCredentials)
        XCTAssertFalse(model.isUsingStoredCredentials)

        // Switching back to the configured provider restores `hasStoredCredentials`.
        model.provider = .s3
        XCTAssertTrue(model.hasStoredCredentials)
        XCTAssertTrue(model.isUsingStoredCredentials)
        XCTAssertTrue(model.credentialsValid)
    }

    // MARK: - P1-6 + P2-3: Shortcut swap guard & SquareCenterLockKeyRecorder policy

    func testSwapSmartScreenshotGuardRequiresCaptureAreaShortcut() {
        let assigned = KeyboardShortcuts.Shortcut(.four, modifiers: [.command, .shift])
        XCTAssertFalse(ShortcutSettingsView.canSwapSmartScreenshotWithCaptureArea(get: { _ in nil }))
        XCTAssertTrue(
            ShortcutSettingsView.canSwapSmartScreenshotWithCaptureArea(get: { name in
                name == .captureArea ? assigned : nil
            })
        )
    }

    func testCenterLockKeyRecorderPassesThroughCommandShortcutsAndCancelsOnEscape() throws {
        func keyEvent(
            keyCode: UInt16,
            characters: String,
            modifiers: NSEvent.ModifierFlags
        ) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        let cmdW = try keyEvent(keyCode: UInt16(kVK_ANSI_W), characters: "w", modifiers: .command)
        let cmdQ = try keyEvent(keyCode: UInt16(kVK_ANSI_Q), characters: "q", modifiers: .command)
        let escape = try keyEvent(keyCode: UInt16(kVK_Escape), characters: "\u{1B}", modifiers: [])
        let space = try keyEvent(keyCode: UInt16(kVK_Space), characters: " ", modifiers: [])
        let letterX = try keyEvent(keyCode: UInt16(kVK_ANSI_X), characters: "x", modifiers: [])

        XCTAssertEqual(CenterLockKeyRecorderPolicy.action(for: cmdW), .cancelAndPassThrough)
        XCTAssertEqual(CenterLockKeyRecorderPolicy.action(for: cmdQ), .cancelAndPassThrough)
        XCTAssertEqual(CenterLockKeyRecorderPolicy.action(for: escape), .cancelAndConsume)
        XCTAssertEqual(CenterLockKeyRecorderPolicy.action(for: space), .ignoreAndConsume)
        if case .record(let recorded) = CenterLockKeyRecorderPolicy.action(for: letterX) {
            XCTAssertEqual(recorded.keyCode, UInt16(kVK_ANSI_X))
        } else {
            XCTFail("Expected .record for letter X")
        }
    }

    // MARK: - P1-2.5: OCR / Translation Save API Key gating & Test Connection without Keychain write

    func testTranslationAPIKeySaveGatingAndDraftConnectionTestWithoutKeychainWrite() async throws {
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "", saved: "", isLoading: false, isOffline: false))
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "   ", saved: "", isLoading: false, isOffline: false))
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-same", saved: "sk-same", isLoading: false, isOffline: false))
        XCTAssertTrue(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-new", saved: "", isLoading: false, isOffline: false))
        XCTAssertTrue(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-updated", saved: "sk-old", isLoading: false, isOffline: false))
        XCTAssertTrue(TextAndTranslationSettingsView.canSaveAPIKey(draft: "", saved: "sk-old", isLoading: false, isOffline: false))
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-new", saved: "", isLoading: true, isOffline: false))
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-new", saved: "", isLoading: false, isOffline: true))

        let (viewModel, _, suite) = try makeViewModel("ocrDraftTest")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let draftConfig = TextAndTranslationSettingsView.testConfiguration(
            draftAPIKey: "  sk-unsaved-draft-key  ",
            endpoint: "https://api.example.com/v1",
            model: "gpt-4o-mini"
        )
        let capturedKey = Mutex<String?>(nil)

        try await viewModel.testTranslationProviderConnection(
            provider: .openAICompatible,
            config: draftConfig,
            targetLanguage: "en",
            translator: { _, _, _, config, _ in
                capturedKey.withLock { $0 = config.apiKey }
                return ProviderTranslationResult(text: "hello", detectedSource: "en")
            }
        )

        XCTAssertEqual(capturedKey.withLock { $0 }, "sk-unsaved-draft-key")
    }

    // MARK: - P0 #8 + #9a/9b: Light-mode Settings glass tokens, adaptive warning color, and bounded Cloud Share sheet/errors

    func testPreferencesGlassPaletteAdaptsLightAndDarkModesWithVisibleLightContrast() {
        let light = PreferencesGlassPalette.forScheme(.light)
        let dark = PreferencesGlassPalette.forScheme(.dark)

        XCTAssertNotEqual(light.cardFill, dark.cardFill)
        XCTAssertNotEqual(light.cardStroke, dark.cardStroke)
        XCTAssertNotEqual(light.sidebarSelectedFill, dark.sidebarSelectedFill)
        XCTAssertNotEqual(light.sidebarBackground, dark.sidebarBackground)
        XCTAssertNotEqual(light.divider, dark.divider)

        // Light mode uses visible translucent white card surface + dark slate hairline rgba(41, 45, 58, 0.10).
        XCTAssertEqual(light.cardFill, .white(0.56))
        XCTAssertEqual(light.cardStroke, .slate(0.10))
        XCTAssertEqual(light.cardGlassTint, .white(0.56))
        XCTAssertEqual(light.cardGlassStroke, .slate(0.10))
        XCTAssertEqual(light.divider, .slate(0.10))
        XCTAssertEqual(light.sidebarFill(isSelected: true, isHovered: false), .slate(0.10))
        XCTAssertEqual(light.sidebarFill(isSelected: false, isHovered: true), .slate(0.055))
        XCTAssertEqual(light.sidebarFill(isSelected: false, isHovered: false), .clear)

        // Dark mode preserves subtle white-tinted glass aesthetics.
        XCTAssertEqual(dark.cardFill, .white(0.04))
        XCTAssertEqual(dark.cardStroke, .white(0.08))
        XCTAssertEqual(dark.cardGlassStroke, .white(0.10))
        XCTAssertEqual(dark.sidebarFill(isSelected: true, isHovered: false), .white(0.12))
        XCTAssertEqual(dark.sidebarFill(isSelected: false, isHovered: true), .white(0.08))
    }

    func testRecoveryWarningColorMatchesLightAndDarkContrastTokens() throws {
        let lightAppearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let darkAppearance = try XCTUnwrap(NSAppearance(named: .darkAqua))

        var lightRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0, 0, 0)
        lightAppearance.performAsCurrentDrawingAppearance {
            let resolved = NSColor.recoveryWarning.usingColorSpace(.sRGB)!
            lightRGB = (resolved.redComponent, resolved.greenComponent, resolved.blueComponent)
        }
        var darkRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0, 0, 0)
        darkAppearance.performAsCurrentDrawingAppearance {
            let resolved = NSColor.recoveryWarning.usingColorSpace(.sRGB)!
            darkRGB = (resolved.redComponent, resolved.greenComponent, resolved.blueComponent)
        }

        // #C76600 on light, #FF9400 on dark
        XCTAssertEqual(lightRGB.r, 199.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(lightRGB.g, 102.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(lightRGB.b, 0.0, accuracy: 0.01)
        XCTAssertEqual(darkRGB.r, 1.0, accuracy: 0.01)
        XCTAssertEqual(darkRGB.g, 148.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(darkRGB.b, 0.0, accuracy: 0.01)
    }

    func testCloudShareWizardSheetDimensionsFitWithinParentSettingsWindow() {
        XCTAssertEqual(CloudShareWizardLayout.sheetWidth, 600)
        XCTAssertEqual(CloudShareWizardLayout.idealSheetHeight, 520)
        XCTAssertEqual(CloudShareWizardLayout.maxSheetHeight, 520)
        XCTAssertLessThan(CloudShareWizardLayout.idealSheetHeight, 560)
        XCTAssertLessThan(CloudShareWizardLayout.minSheetHeight, 480)
        XCTAssertGreaterThanOrEqual(CloudShareWizardLayout.errorDetailMaxHeight, 72)
        XCTAssertLessThanOrEqual(CloudShareWizardLayout.errorDetailMaxHeight, 96)
    }

    func testPreferencesBoundedErrorTextCapsLongDiagnosticsEvenInsideOuterScrollView() {
        let shortHost = NSHostingView(
            rootView: PreferencesBoundedErrorText(text: "HTTP 502: Bad Gateway", maxHeight: 88)
                .frame(width: 360)
        )
        shortHost.layoutSubtreeIfNeeded()
        let shortHeight = shortHost.fittingSize.height
        XCTAssertGreaterThan(shortHeight, 0)
        XCTAssertLessThan(shortHeight, 40)

        let hugeBody = "HTTP 504: " + String(repeating: "<html><body>gateway timeout detail line</body></html>\n", count: 30)
        let longHost = NSHostingView(
            rootView: PreferencesBoundedErrorText(text: hugeBody, maxHeight: 88)
                .frame(width: 360)
        )
        longHost.layoutSubtreeIfNeeded()
        let longHeight = longHost.fittingSize.height
        XCTAssertLessThanOrEqual(longHeight, 89)
        XCTAssertGreaterThanOrEqual(longHeight, 72)
    }
}
