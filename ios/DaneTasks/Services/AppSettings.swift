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

/// The token stays in Keychain; UserDefaults also remembers the displayed URL.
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
    private(set) var credentialError: String?

    private enum Keys {
        static let serverURL = "serverURL"
        static let widgetConnection = "widgetConnection"
    }

    init(defaults: UserDefaults = .standard, loadCredentials: Bool = true) {
        self.defaults = defaults
        widgetConnectionID = defaults.string(forKey: Keys.widgetConnection).flatMap(UUID.init(uuidString:)) ?? UUID()
        let url = defaults.string(forKey: Keys.serverURL) ?? ""
        serverURL = url
        hasToken = false
        isConfigured = false
        if loadCredentials { restoreCredentials() }
    }

    /// A background launch before first unlock cannot read this-device-only
    /// credentials. Retry after unlock instead of requiring a new token.
    func retryCredentialAccessIfNeeded() {
        guard credentialError != nil else { return }
        let previous = configuration.get()
        restoreCredentials()
        if previous != configuration.get() { onConnectionChange?() }
    }

    private func restoreCredentials() {
        credentialError = nil
        guard !serverURL.isEmpty else { return }
        do {
            if let saved = try SavedConnection.read() {
                apply(saved)
                try KeychainStore.legacyToken.delete()
            } else if let url = ServerConfiguration.normalizedBaseURL(from: serverURL),
                      let data = try KeychainStore.legacyToken.read(),
                      let token = String(data: data, encoding: .utf8), !token.isEmpty {
                let saved = SavedConnection(id: widgetConnectionID, baseURL: url, token: token)
                // Delete the private entry only after the new entry was written.
                try saved.save()
                apply(saved)
                try KeychainStore.legacyToken.delete()
            }
        } catch { credentialError = error.localizedDescription }
    }

    /// Saves the URL, and the token if `token` is not empty. Returns an error
    /// message for the user, or nil on success.
    func save(serverURL input: String, token newToken: String) -> String? {
        let trimmedURL = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = ServerConfiguration.normalizedBaseURL(from: trimmedURL) else {
            return "Enter a server address such as https://tasks.example.com."
        }
        guard url.user == nil, url.password == nil else {
            return "Use a server address without a username or password. Enter the token separately."
        }
        let trimmedToken = newToken.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            // A blank field preserves an existing token only for an explicitly
            // configured installation (never resurrect one after reinstall).
            var token = trimmedToken
            if token.isEmpty, !serverURL.isEmpty {
                guard url == ServerConfiguration.normalizedBaseURL(from: serverURL) else {
                    return "Enter the token for the new server address."
                }
                if let saved = try SavedConnection.read() {
                    guard saved.baseURL == url else { return "Enter the token for the new server address." }
                    token = saved.token
                } else if let legacy = try KeychainStore.legacyToken.read() {
                    token = String(data: legacy, encoding: .utf8) ?? ""
                }
            }
            if token.isEmpty {
                // Preserve URL-only setup, but don't pair that URL with an
                // orphaned Keychain entry (for example after reinstalling).
                try removeToken()
                defaults.set(url.absoluteString, forKey: Keys.serverURL)
                serverURL = url.absoluteString
                return nil
            }
            let changed = configuration.get() != ServerConfiguration(baseURL: url, token: token)
            let saved = SavedConnection(id: changed ? UUID() : widgetConnectionID, baseURL: url, token: token)
            try saved.save()
            apply(saved)
            if changed { onConnectionChange?() }
            try KeychainStore.legacyToken.delete()
            credentialError = nil
        } catch { return error.localizedDescription }
        return nil
    }

    func removeToken() throws {
        try KeychainStore.legacyToken.delete()
        try KeychainStore.connection.delete()
        credentialError = nil
        hasToken = false
        isConfigured = false
        configuration.set(nil)
        widgetConnectionID = UUID()
        defaults.set(widgetConnectionID.uuidString, forKey: Keys.widgetConnection)
        onConnectionChange?()
    }

    private func apply(_ saved: SavedConnection) {
        configuration.set(saved.configuration)
        hasToken = true
        isConfigured = true
        widgetConnectionID = saved.id
        serverURL = saved.baseURL.absoluteString
        defaults.set(serverURL, forKey: Keys.serverURL)
        defaults.set(saved.id.uuidString, forKey: Keys.widgetConnection)
    }
}
