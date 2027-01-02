// App/Sources/Capture/CaptureNotifications.swift
import Foundation
import ShareKit
import UserNotifications

extension Notification.Name {
    /// Posted after the desktop (including any system alert) has been frozen.
    static let capsoCaptureDidFreezeDesktop = Notification.Name("capsoCaptureDidFreezeDesktop")
    /// Posted after the interactive capture overlay has been dismissed.
    static let capsoCaptureDidEnd = Notification.Name("capsoCaptureDidEnd")
}

@MainActor
struct CaptureNotificationDelivery {
    var authorizationStatus: () async -> UNAuthorizationStatus = {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
    var authorize: () async throws -> Bool = {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }
    var send: (UNNotificationRequest) async throws -> Void = {
        try await UNUserNotificationCenter.current().add($0)
    }
    var showFailure: (String) -> Void = { CloudAccess.shared.notices.present($0, actions: []) }

    @discardableResult
    func uploadFailed(_ error: Error, activity: UploadActivity) -> Task<Void, Never>? {
        // Cancellation and failures already presented by Capso Cloud stop here.
        guard let message = CaptureCoordinator.uploadFailureMessage(error, activity: activity) else { return nil }
        let title = String(localized: "Cloud share failed")
        guard activity.automatic else { return post(title: title, body: message) }

        // Error descriptions can contain local paths, signed URLs or credentials.
        let body: String
        switch error as? ShareError {
        case .invalidCredentials, .quotaExceeded, .publicAccessUnreachable, .notConfigured, .offline:
            body = message
        case .network:
            body = String(localized: "Network error reaching storage.")
        case .invalidURLPrefix:
            body = String(localized: "That URL prefix doesn't look right.")
        case .unknown, nil:
            // ShareKit also wraps its own localized server error as an unknown error.
            let safeReasons = [
                String(localized: "The server couldn’t complete the request. Try again."),
                String(localized: "Couldn't prepare recording for upload."),
                String(localized: "Couldn't encode capture for upload."),
                "Bucket not found — verify the bucket name in Cloud Share settings",
                "Invalid S3 endpoint URL"
            ]
            body = safeReasons.first { $0 == message } ?? ""
        }
        let fallback = body.isEmpty ? title : String(localized: "Upload failed: \(body)")
        return post(title: title, body: body, fallback: fallback)
    }

    // A permission prompt must not keep the transfer active.
    @discardableResult
    func post(title: String, body: String, fallback: String? = nil) -> Task<Void, Never> {
        Task {
            if let fallback {
                let status = await authorizationStatus()
                guard status == .authorized else {
                    showFailure(fallback)
                    // The answer only affects future notifications.
                    if status == .notDetermined {
                        Task { _ = try? await authorize() }
                    }
                    return
                }
            } else {
                guard (try? await authorize()) == true else { return }
            }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            do {
                try await send(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            } catch {
                if let fallback { showFailure(fallback) }
            }
        }
    }
}
