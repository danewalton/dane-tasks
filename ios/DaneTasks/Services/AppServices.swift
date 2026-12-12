import DaneTasksKit
import Foundation
import Observation
import UserNotifications

enum AppTab: Hashable {
    case inbox, today, lists, search, settings
}

struct ItemRoute: Identifiable, Hashable {
    let id: String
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

    static func live() -> AppServices {
        let settings = AppSettings()
        let configuration = settings.configuration
        let api = APIClient(configuration: { configuration.get() })
        let badgeUpdater = BadgeUpdater { count in
            try await UNUserNotificationCenter.current().setBadgeCount(count)
        }
        let store = TaskStore(
            api: api,
            cache: LocalCache(directory: LocalCache.defaultDirectory()),
            badgeUpdater: badgeUpdater
        )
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
            settings: AppSettings(defaults: UserDefaults(suiteName: "DaneTasksPreview") ?? .standard),
            store: TaskStore(api: api, cache: nil, initialState: .sample()),
            push: PushRegistrar(api: api),
            connectivity: nil
        )
    }
}
