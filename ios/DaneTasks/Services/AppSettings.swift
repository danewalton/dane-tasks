import DaneTasksKit
import Foundation
import Observation

/// Thread-safe holder for the current server URL and token.
///
/// `APIClient` reads it on every request, from any thread, including while the
/// app handles a notification button in the background.
final class ConfigurationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ServerConfiguration?

    func get() -> ServerConfiguration? {
        lock.withLock { value }
    }

    func set(_ newValue: ServerConfiguration?) {
        lock.withLock { value = newValue }
    }
}

/// Server URL (UserDefaults) and API token (Keychain only).
@MainActor
@Observable
final class AppSettings {
    private(set) var serverURL: String
    private(set) var hasToken: Bool
    private(set) var isConfigured: Bool

    let configuration = ConfigurationBox()
    private(set) var widgetConnectionID: UUID
    var onConnectionChange: (() -> Void)?

    private let defaults: UserDefaults
    private let keychain: KeychainStore

    private enum Keys {
        static let serverURL = "serverURL"
        static let widgetConnection = "widgetConnection"
    }

    init(defaults: UserDefaults = .standard, keychain: KeychainStore = .apiToken) {
        self.defaults = defaults
        self.keychain = keychain
        widgetConnectionID = defaults.string(forKey: Keys.widgetConnection).flatMap(UUID.init(uuidString:)) ?? UUID()
        let url = defaults.string(forKey: Keys.serverURL) ?? ""
        let token = keychain.read() ?? ""
        serverURL = url
        hasToken = !token.isEmpty
        isConfigured = false
        defaults.set(widgetConnectionID.uuidString, forKey: Keys.widgetConnection)
        apply(url: url, token: token)
    }

    /// Saves the URL, and the token if `token` is not empty. Returns an error
    /// message for the user, or nil on success.
    func save(serverURL input: String, token newToken: String) -> String? {
        let trimmedURL = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = ServerConfiguration.normalizedBaseURL(from: trimmedURL) else {
            return "Enter a server address such as https://tasks.example.com."
        }
        let trimmedToken = newToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            do {
                try keychain.write(trimmedToken)
            } catch {
                return error.localizedDescription
            }
        }
        defaults.set(url.absoluteString, forKey: Keys.serverURL)
        serverURL = url.absoluteString
        let token = trimmedToken.isEmpty ? (keychain.read() ?? "") : trimmedToken
        hasToken = !token.isEmpty
        changeConnection(url: serverURL, token: token)
        return nil
    }

    func removeToken() throws {
        try keychain.delete()
        hasToken = false
        changeConnection(url: serverURL, token: "")
    }

    private func changeConnection(url: String, token: String) {
        let previous = configuration.get()
        apply(url: url, token: token)
        if configuration.get() != previous {
            widgetConnectionID = UUID()
            defaults.set(widgetConnectionID.uuidString, forKey: Keys.widgetConnection)
            onConnectionChange?()
        }
    }

    private func apply(url: String, token: String) {
        if let baseURL = ServerConfiguration.normalizedBaseURL(from: url), !token.isEmpty {
            configuration.set(ServerConfiguration(baseURL: baseURL, token: token))
            isConfigured = true
        } else {
            configuration.set(nil)
            isConfigured = false
        }
    }
}
