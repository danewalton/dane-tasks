import DaneTasksKit
import SwiftUI

@main
struct DaneTasksApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .appEnvironment(appDelegate.services)
        }
    }
}

extension View {
    /// Puts the shared objects into the SwiftUI environment.
    @MainActor
    func appEnvironment(_ services: AppServices) -> some View {
        environment(services.store)
            .environment(services.settings)
            .environment(services.push)
            .environment(services.router)
    }
}
