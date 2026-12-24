import Foundation
import Synchronization
import Testing
@testable import SharedKit

@Suite("PermissionKind & PermissionManager")
struct PermissionKindTests {
    @Test("System Settings URLs point at the expected privacy panes")
    func systemSettingsURLs() {
        #expect(PermissionKind.screenRecording.settingsURL.absoluteString.contains("Privacy_ScreenCapture"))
        #expect(PermissionKind.accessibility.settingsURL.absoluteString.contains("Privacy_Accessibility"))
        #expect(PermissionKind.inputMonitoring.settingsURL.absoluteString.contains("Privacy_ListenEvent"))
        #expect(PermissionKind.camera.settingsURL.absoluteString.contains("Privacy_Camera"))
        #expect(PermissionKind.microphone.settingsURL.absoluteString.contains("Privacy_Microphone"))
        #expect(PermissionKind.speechRecognition.settingsURL.absoluteString.contains("Privacy_SpeechRecognition"))
    }

    @Test("Denied and restricted promptable permissions map to Open Settings")
    func primaryActionMapping() {
        for kind in [PermissionKind.camera, .microphone, .speechRecognition] {
            #expect(kind.primaryAction(for: .notDetermined) == .request)
            #expect(kind.primaryAction(for: .authorized) == .openSettings)
            #expect(kind.primaryAction(for: .denied) == .openSettings)
            #expect(kind.primaryAction(for: .restricted) == .openSettings)
        }

        for kind in [PermissionKind.screenRecording, .accessibility, .inputMonitoring] {
            for status in [PermissionAuthorizationStatus.notDetermined, .authorized, .denied, .restricted] {
                #expect(kind.primaryAction(for: status) == .openSettings)
            }
        }
    }

    @MainActor
    @Test("Denied or restricted camera, microphone, and speech actions open System Settings directly")
    func deniedAndRestrictedOpenSettingsDirectly() async {
        for status in [PermissionAuthorizationStatus.denied, .restricted] {
            let openedURLs = Mutex<[URL]>([])
            let requestCalls = Mutex(0)
            let client = PermissionSystemClient(
                cameraStatus: { status },
                requestCamera: {
                    requestCalls.withLock { $0 += 1 }
                    return false
                },
                microphoneStatus: { status },
                requestMicrophone: {
                    requestCalls.withLock { $0 += 1 }
                    return false
                },
                speechRecognitionStatus: { status },
                requestSpeechRecognition: {
                    requestCalls.withLock { $0 += 1 }
                    return status
                },
                openSettingsURL: { url in
                    openedURLs.withLock { $0.append(url) }
                }
            )

            let manager = PermissionManager(client: client)
            await manager.requestOrOpenSettings(for: .camera)
            await manager.requestOrOpenSettings(for: .microphone)
            await manager.requestOrOpenSettings(for: .speechRecognition)

            #expect(requestCalls.withLock { $0 } == 0)
            #expect(openedURLs.withLock { $0 } == [
                PermissionKind.camera.settingsURL,
                PermissionKind.microphone.settingsURL,
                PermissionKind.speechRecognition.settingsURL,
            ])
            #expect(manager.cameraStatus == status)
            #expect(manager.microphoneStatus == status)
            #expect(manager.speechRecognitionStatus == status)
            #expect(manager.primaryAction(for: .camera) == .openSettings)
            #expect(manager.primaryAction(for: .microphone) == .openSettings)
            #expect(manager.primaryAction(for: .speechRecognition) == .openSettings)
        }
    }

    @MainActor
    @Test("Declined notDetermined request transitions to denied and subsequent click opens System Settings")
    func declinedRequestTransitionsToDeniedThenOpensSettings() async {
        let cameraLiveStatus = Mutex<PermissionAuthorizationStatus>(.notDetermined)
        let micLiveStatus = Mutex<PermissionAuthorizationStatus>(.notDetermined)
        let speechLiveStatus = Mutex<PermissionAuthorizationStatus>(.notDetermined)
        let openedURLs = Mutex<[URL]>([])

        let client = PermissionSystemClient(
            cameraStatus: { cameraLiveStatus.withLock { $0 } },
            requestCamera: {
                cameraLiveStatus.withLock { $0 = .denied }
                return false
            },
            microphoneStatus: { micLiveStatus.withLock { $0 } },
            requestMicrophone: {
                micLiveStatus.withLock { $0 = .denied }
                return false
            },
            speechRecognitionStatus: { speechLiveStatus.withLock { $0 } },
            requestSpeechRecognition: {
                speechLiveStatus.withLock { $0 = .denied }
                return .denied
            },
            openSettingsURL: { url in
                openedURLs.withLock { $0.append(url) }
            }
        )

        let manager = PermissionManager(client: client)
        manager.checkCameraPermission()
        manager.checkMicrophonePermission()
        manager.checkSpeechRecognitionPermission()

        #expect(manager.primaryAction(for: .camera) == .request)
        #expect(manager.primaryAction(for: .microphone) == .request)
        #expect(manager.primaryAction(for: .speechRecognition) == .request)

        // First click prompts and user denies -> updates status to .denied and switches action to .openSettings.
        await manager.requestOrOpenSettings(for: .camera)
        await manager.requestOrOpenSettings(for: .microphone)
        await manager.requestOrOpenSettings(for: .speechRecognition)

        #expect(manager.cameraStatus == .denied)
        #expect(manager.microphoneStatus == .denied)
        #expect(manager.speechRecognitionStatus == .denied)
        #expect(!manager.cameraGranted)
        #expect(!manager.microphoneGranted)
        #expect(!manager.speechRecognitionGranted)
        #expect(manager.primaryAction(for: .camera) == .openSettings)
        #expect(manager.primaryAction(for: .microphone) == .openSettings)
        #expect(manager.primaryAction(for: .speechRecognition) == .openSettings)
        #expect(openedURLs.withLock { $0 }.isEmpty)

        // Second click opens System Settings directly instead of being a dead button.
        await manager.requestOrOpenSettings(for: .camera)
        await manager.requestOrOpenSettings(for: .microphone)
        await manager.requestOrOpenSettings(for: .speechRecognition)

        #expect(openedURLs.withLock { $0 } == [
            PermissionKind.camera.settingsURL,
            PermissionKind.microphone.settingsURL,
            PermissionKind.speechRecognition.settingsURL,
        ])
    }
}
