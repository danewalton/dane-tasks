import AppIntents
import Foundation

struct CompleteWidgetTask: AppIntent {
    static let title: LocalizedStringResource = "Complete Task"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Task") var itemID: String
    @Parameter(title: "Connection") var connectionID: String

    init() {}

    init(itemID: String, connectionID: UUID) {
        self.itemID = itemID
        self.connectionID = connectionID.uuidString
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await complete()
        return .result()
    }

    @MainActor
    private func complete() async throws {
        #if WIDGET_EXTENSION
        throw WidgetError.unavailable
        #else
        let services = AppServices.shared
        guard services.settings.isConfigured, services.settings.widgetConnectionID.uuidString == connectionID,
              let item = services.store.state.item(id: itemID), !item.isPlaceholder
        else { throw WidgetError.unavailable }
        if !item.isCompleted {
            guard await services.store.complete(itemID: itemID) else {
                throw WidgetError.rejected(services.store.alertMessage ?? "The task couldn't be completed.")
            }
            await services.store.waitForBadgeUpdates()
        }
        #endif
    }
}

// Run in the host app, even on a cold launch: there is only one writer to the offline outbox.
@available(iOSApplicationExtension, unavailable)
extension CompleteWidgetTask: ForegroundContinuableIntent {}
