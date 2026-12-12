import DaneTasksKit
import Foundation
import Observation
import UIKit
import UserNotifications

extension DeviceEnvironment {
    /// Debug builds get APNs sandbox tokens. Release, TestFlight and App Store
    /// builds get production tokens.
    static var current: DeviceEnvironment {
        #if DEBUG
        .sandbox
        #else
        .production
        #endif
    }
}

/// Asks for notification permission, gets the APNs device token, and sends it
/// to `POST /api/devices`.
@MainActor
@Observable
final class PushRegistrar {
    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    private(set) var deviceToken: String?
    /// True once the server accepted the current token.
    private(set) var isRegisteredWithServer = false
    private(set) var lastError: String?

    private let api: any TasksAPI

    init(api: any TasksAPI) {
        self.api = api
    }

    /// The notification buttons. None of them open the app, so iOS runs them in
    /// the background, also from the Lock Screen.
    static var reminderCategory: UNNotificationCategory {
        let actions = ReminderAction.allCases.map { action in
            UNNotificationAction(identifier: action.rawValue, title: action.title, options: [])
        }

        return UNNotificationCategory(
            identifier: ReminderNotification.categoryIdentifier,
            actions: actions,
            intentIdentifiers: [],
            options: []
        )
    }

    static var notificationCategories: Set<UNNotificationCategory> {
        var categories: Set<UNNotificationCategory> = [reminderCategory]
        for count in 0...DigestNotification.actionLimit {
            let actions = (0..<count).map { index in
                UNNotificationAction(identifier: DigestNotification.doneIdentifier(number: index + 1),
                                     title: "Done #\(index + 1)", options: [])
            }
            categories.insert(UNNotificationCategory(identifier: DigestNotification.category(count: count),
                                                      actions: actions, intentIdentifiers: [], options: []))
        }
        return categories
    }

    /// Call with allowPrompt only after saving credentials or an explicit tap.
    func requestPermissionAndRegister(allowPrompt: Bool = true) async {
        let center = UNUserNotificationCenter.current()
        await refreshAuthorization()
        let status: NotificationRegistrationPolicy.Authorization
        switch authorization {
        case .notDetermined: status = .notDetermined
        case .authorized, .provisional, .ephemeral: status = .allowed
        default: status = .denied
        }
        let action = NotificationRegistrationPolicy.action(authorization: status, allowPrompt: allowPrompt)
        if action == .requestPermission {
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            } catch {
                lastError = error.localizedDescription
            }
            await refreshAuthorization()
        }
        switch authorization {
        case .authorized, .provisional, .ephemeral:
            UIApplication.shared.registerForRemoteNotifications()
            await sendTokenToServer()
        default:
            break
        }
    }

    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func didReceive(deviceToken data: Data) async {
        deviceToken = DeviceToken.hexString(from: data)
        await sendTokenToServer()
    }

    func didFailToRegister(_ error: Error) {
        lastError = "Could not get a push token: \(error.localizedDescription)"
    }

    /// Sends the token again, for example after the server URL or token changes.
    func sendTokenToServer() async {
        guard let deviceToken else { return }
        do {
            try await api.registerDevice(DeviceRegistration(token: deviceToken, environment: .current))
            isRegisteredWithServer = true
            lastError = nil
        } catch {
            isRegisteredWithServer = false
            lastError = (error as? APIError)?.userMessage ?? error.localizedDescription
        }
    }
}
