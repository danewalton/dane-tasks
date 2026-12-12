import DaneTasksKit
import Foundation
import Observation
import UserNotifications
import WidgetKit

enum AppTab: Hashable {
    case inbox, today, lists, search, settings
}

struct ItemRoute: Identifiable, Hashable {
    let id: String
    let initialItem: TaskItem?

    init(id: String, initialItem: TaskItem? = nil) {
        self.id = id
        self.initialItem = initialItem
    }
}

struct ListRoute: Hashable {
    let id: String
}

/// Which tab and sheet are showing. Notification taps use it to open an item.
@MainActor
@Observable
final class AppRouter {
    var selectedTab: AppTab = .inbox
    var editingItem: ItemRoute?
    var isCapturing = false
    /// True while a screen shows its add-task bar, which replaces the "+" button.
    var isComposing = false

    func showToday(isConfigured: Bool) {
        isCapturing = false
        editingItem = nil
        selectedTab = isConfigured ? .today : .settings
    }
}

/// Everything the app shares between screens and the notification handler.
@MainActor
final class AppServices {
    let settings: AppSettings
    let store: TaskStore
    let push: PushRegistrar
    let router = AppRouter()
    private let connectivity: ConnectivityMonitor?

    private init(settings: AppSettings, store: TaskStore, push: PushRegistrar, connectivity: ConnectivityMonitor?) {
        self.settings = settings
        self.store = store
        self.push = push
        self.connectivity = connectivity
    }

    static let shared = live()

    private static func live() -> AppServices {
        let settings = AppSettings()
        let configuration = settings.configuration
        let api = APIClient(configuration: { configuration.get() })
        let badgeUpdater = BadgeUpdater { count in
            try await UNUserNotificationCenter.current().setBadgeCount(count)
        }
        var previousWidget: WidgetSnapshot?
        let store = TaskStore(
            api: api,
            cache: LocalCache(directory: LocalCache.defaultDirectory()),
            badgeUpdater: badgeUpdater,
            publishWidgetState: { state, refreshedAt in
                guard settings.isConfigured else { return }
                // A cold launch can complete a cached task before the first fetch.
                // Only publish that cache if the widget belongs to the same connection.
                if refreshedAt == nil, previousWidget == nil { previousWidget = try WidgetFile.read() }
                guard refreshedAt != nil || previousWidget?.connectionID == settings.widgetConnectionID,
                      let syncedAt = refreshedAt ?? previousWidget?.syncedAt else { return }
                let next = WidgetSnapshot(state: state, connectionID: settings.widgetConnectionID, syncedAt: syncedAt)
                guard previousWidget != next else { return }
                try WidgetFile.write(next)
                previousWidget = next
                WidgetCenter.shared.reloadAllTimelines()
            }
        )
        settings.onConnectionChange = { [weak store] in
            store?.connectionDidChange()
            previousWidget = nil
            do { try WidgetFile.clear() }
            catch { store?.alertMessage = "Could not clear widgets: \(error.localizedDescription)" }
            WidgetCenter.shared.reloadAllTimelines()
        }
        if !settings.isConfigured && settings.credentialError == nil { settings.onConnectionChange?() }
        if let credentialError = settings.credentialError { store.alertMessage = credentialError }
        badgeUpdater.onError = { [weak store] error in
            store?.alertMessage = "Could not update the app badge: \(error.localizedDescription)"
        }
        let services = AppServices(
            settings: settings,
            store: store,
            push: PushRegistrar(api: api),
            connectivity: ConnectivityMonitor()
        )
        services.connectivity?.start { [weak store] in
            Task { await store?.refresh() }
        }
        return services
    }

    /// Sample data and no server, for SwiftUI previews.
    static func preview() -> AppServices {
        let api = APIClient(configuration: { nil })
        return AppServices(
            settings: AppSettings(defaults: UserDefaults(suiteName: "DaneTasksPreview") ?? .standard, loadCredentials: false),
            store: TaskStore(api: api, cache: nil, initialState: .sample()),
            push: PushRegistrar(api: api),
            connectivity: nil
        )
    }
}
