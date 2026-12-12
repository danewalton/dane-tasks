import DaneTasksKit
import SwiftUI

struct RootTabView: View {
    @Environment(TaskStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(AppRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.selectedTab) {
            NavigationStack { InboxView() }
                .tabItem { Label("Inbox", systemImage: "tray") }
                .tag(AppTab.inbox)
            NavigationStack { TodayView() }
                .tabItem { Label("Today", systemImage: "star") }
                .tag(AppTab.today)
            NavigationStack { ListsOverviewView() }
                .tabItem { Label("Lists", systemImage: "list.bullet") }
                .tag(AppTab.lists)
            NavigationStack { SearchView(api: store.api) }
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(AppTab.search)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gear") }
                .tag(AppTab.settings)
        }
        .sheet(isPresented: $router.isCapturing) {
            QuickCaptureSheet()
        }
        .sheet(item: $router.editingItem) { route in
            ItemEditorSheet(itemID: route.id, initialItem: route.initialItem)
        }
        .storeAlert()
        .onOpenURL { url in
            guard url.scheme == "danetasks", let host = url.host,
                  WidgetList(rawValue: host) != nil || host == "capture" else { return }
            if host == "today" {
                router.showToday(isConfigured: settings.isConfigured)
                return
            }
            router.editingItem = nil
            router.isCapturing = settings.isConfigured && host == "capture"
            router.selectedTab = settings.isConfigured ? .inbox : .settings
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Launch shows the cached state at once; this fetches fresh state
            // and sends anything waiting in the outbox.
            guard phase == .active else { return }
            settings.retryCredentialAccessIfNeeded()
            Task { await store.refresh() }
        }
        .task {
            if !settings.isConfigured {
                router.selectedTab = .settings
            }
        }
    }
}

#Preview {
    RootTabView()
        .appEnvironment(.preview())
}
