import DaneTasksKit
import UIKit
import UserNotifications

/// App launch, APNs registration, and the `REMINDER_ACTIONS` buttons.
///
/// A Lock Screen button tap goes like this:
/// 1. iOS launches or wakes the app in the background and calls `didReceive`.
/// 2. `TaskStore` applies the change locally and calls the server.
/// 3. If the server can't be reached, the change waits in the outbox and is
///    sent on the next launch, foreground, or network change.
/// 4. Only then is the completion handler called, so iOS keeps the app awake
///    for the request (the API client times out after 20 seconds).
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    // Lazy so it is built on the main actor at first use, not in NSObject's
    // nonisolated init().
    private(set) lazy var services = AppServices.shared

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(PushRegistrar.notificationCategories)
        Task { await services.push.requestPermissionAndRegister(allowPrompt: false) }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await services.push.didReceive(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        services.push.didFailToRegister(error)
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // Read plain values here; the response object is not Sendable.
        let actionID = response.actionIdentifier
        let content = response.notification.request.content
        let itemID = ReminderNotification.itemID(from: content.userInfo)
        let digestIDs = DigestNotification.itemIDs(category: content.categoryIdentifier, userInfo: content.userInfo)
        Task { @MainActor in
            if let digestIDs {
                if let id = DigestNotification.itemID(for: actionID, in: digestIDs) {
                    await self.handle(actionID: ReminderAction.complete.rawValue, itemID: id)
                } else if actionID == UNNotificationDefaultActionIdentifier {
                    let configured = self.services.settings.isConfigured
                    self.services.router.showToday(isConfigured: configured)
                    if configured { await self.services.store.refresh() }
                }
            } else {
                await self.handle(actionID: actionID, itemID: itemID)
            }
            completionHandler()
        }
    }

    /// Shows reminders as banners while the app is open, too.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
        // Never present aps.badge: it may predate local/offline changes.
        Task { @MainActor in await self.services.store.refresh() }
    }

    private func handle(actionID: String, itemID: String?) async {
        guard let itemID else { return }
        if let action = ReminderAction(rawValue: actionID) {
            await services.store.handleReminderAction(action, itemID: itemID)
            await services.store.refresh()
            await services.store.waitForBadgeUpdates()
            return
        }
        if actionID == UNNotificationDefaultActionIdentifier {
            // Tapping the alert itself opens the item. Refresh first in case it
            // was created after the last sync.
            if services.store.state.item(id: itemID) == nil {
                await services.store.refresh()
            }
            services.router.editingItem = ItemRoute(id: itemID)
        }
    }
}
