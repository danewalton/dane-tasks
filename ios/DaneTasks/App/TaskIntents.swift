import AppIntents
import DaneTasksKit
import Foundation

private struct ActionFailure: LocalizedError {
    let errorDescription: String?
    init(_ error: Error) { errorDescription = TaskEntryError.message(for: error) }
    init(errorDescription: String) { self.errorDescription = errorDescription }
}

@MainActor
private func shortcutTasks() throws -> ShortcutTasks {
    let settings = AppServices.shared.settings
    settings.retryCredentialAccessIfNeeded()
    guard let configuration = settings.configuration.get() else {
        if let message = settings.credentialError { throw ActionFailure(errorDescription: message) }
        throw TaskEntryError.notConfigured
    }
    return ShortcutTasks(api: APIClient { configuration }, connectionID: settings.widgetConnectionID)
}

struct AddTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Task"
    static let description = IntentDescription("Capture a task in your own words, including dates and lists.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Task", requestValueDialog: "What would you like to add?")
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Add \(\.$text)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await shortcutTasks().add(text)
            await AppServices.shared.store.refresh()
            if result.warning != nil {
                return .result(dialog: "Saved to Inbox. The server couldn’t interpret the capture, so it kept your text.")
            }
            if result.items.count == 1, let item = result.items.first {
                return .result(dialog: "Added \(item.title).")
            }
            return .result(dialog: "Added \(result.items.count) tasks.")
        } catch { throw ActionFailure(error) }
    }
}

struct ShowTodayIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Today"
    static let description = IntentDescription("Open overdue tasks and today’s tasks in Tasks.")
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let services = AppServices.shared
        services.settings.retryCredentialAccessIfNeeded()
        services.router.showToday(isConfigured: services.settings.isConfigured)
        if !services.settings.isConfigured {
            return .result(dialog: "Set up your connection in Tasks Settings first.")
        }
        return .result(dialog: "Here’s Today.")
    }
}

struct OpenTaskEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Open Task")
    static let defaultQuery = OpenTaskQuery()
    let id: String
    let title: String
    let detail: String

    init(_ task: ShortcutTask) {
        id = task.id
        title = task.title
        detail = [task.list, task.due?.formatted(date: .abbreviated, time: .shortened)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(detail)", image: .init(systemName: "circle"))
    }
}

struct OpenTaskQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [OpenTaskEntity] {
        guard !identifiers.isEmpty else { return [] }
        let entities = try await load()
        let byID = Dictionary(uniqueKeysWithValues: entities.map { ($0.id, $0) })
        return identifiers.compactMap { byID[$0] }
    }

    func entities(matching string: String) async throws -> [OpenTaskEntity] {
        try await load(matching: string)
    }

    func suggestedEntities() async throws -> [OpenTaskEntity] {
        Array(try await load().prefix(20))
    }

    @MainActor
    private func load(matching query: String = "") async throws -> [OpenTaskEntity] {
        do { return try await shortcutTasks().choices(matching: query).map(OpenTaskEntity.init) }
        catch { throw ActionFailure(error) }
    }
}

struct CompleteTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Complete Task"
    static let description = IntentDescription("Choose an open task and mark it complete.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Task", requestValueDialog: "Which task did you finish?")
    var task: OpenTaskEntity

    static var parameterSummary: some ParameterSummary { Summary("Complete \(\.$task)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let saved = try await shortcutTasks().complete(selection: task.id)
            await AppServices.shared.store.refresh()
            return .result(dialog: "Completed \(saved.title).")
        } catch { throw ActionFailure(error) }
    }
}

struct TasksShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AddTaskIntent(), phrases: ["Add a task in \(.applicationName)"],
                    shortTitle: "Add Task", systemImageName: "plus.circle")
        AppShortcut(intent: ShowTodayIntent(), phrases: ["Show today in \(.applicationName)"],
                    shortTitle: "Show Today", systemImageName: "sun.max")
        AppShortcut(intent: CompleteTaskIntent(), phrases: ["Complete a task in \(.applicationName)"],
                    shortTitle: "Complete Task", systemImageName: "checkmark.circle")
    }
}
