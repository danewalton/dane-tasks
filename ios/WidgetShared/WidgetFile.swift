import DaneTasksKit
import Foundation

enum WidgetFile {
    static var url: URL {
        get throws {
            guard let group = Bundle.main.object(forInfoDictionaryKey: "WidgetAppGroup") as? String,
                  let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
            else { throw WidgetError.missingGroup }
            return container.appendingPathComponent("widget-tasks-v1.json")
        }
    }

    static func read() throws -> WidgetSnapshot? {
        do {
            return try JSONDecoder().decode(WidgetSnapshot.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    static func write(_ snapshot: WidgetSnapshot) throws {
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func clear() throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { return }
    }
}

enum WidgetError: LocalizedError {
    case missingGroup, unavailable, rejected(String)

    var errorDescription: String? {
        switch self {
        case .missingGroup: "Tasks can't access its widget storage. Check the App Group signing settings."
        case .unavailable: "Open Tasks and refresh before checking off this task."
        case .rejected(let message): message
        }
    }
}
