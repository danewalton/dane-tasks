import DaneTasksKit
import Foundation
import Security

/// One generic-password Keychain entry. Only the app and share extension have
/// the dedicated access group; the widget's App Group is not a credential store.
struct KeychainStore: Sendable {
    let service: String
    let account: String
    let accessGroup: String

    static var connection: KeychainStore {
        get throws {
            try entry("connection-v1", groupKey: "TasksKeychainGroup")
        }
    }

    static var legacyToken: KeychainStore {
        get throws { try entry("API_TOKEN", groupKey: "TasksPrivateKeychainGroup") }
    }

    private static func entry(_ account: String, groupKey: String) throws -> Self {
        guard let group = Bundle.main.object(forInfoDictionaryKey: groupKey) as? String,
              !group.isEmpty, !group.contains("$(") else { throw KeychainError(status: errSecMissingEntitlement) }
        return Self(service: "DaneTasks", account: account, accessGroup: group)
    }

    func read() throws -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let data = result as? Data else { throw KeychainError(status: errSecDecode) }
        return data
    }

    func write(_ value: Data) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let query = baseQuery.merging(attributes) { _, new in new }
            let addStatus = SecItemAdd(query as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        if status == errSecInteractionNotAllowed {
            return "Unlock your iPhone to use the saved Tasks connection."
        }
        if status == errSecMissingEntitlement {
            return "Tasks can’t access its Keychain group. Check the app and share extension signing settings."
        }
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "Could not access the Keychain (\(detail))."
    }
}

/// Store URL, token, and generation atomically: a new token can never be sent
/// to the old URL when Settings changes while the share sheet is open.
struct SavedConnection: Codable {
    let id: UUID
    let baseURL: URL
    let token: String

    var configuration: ServerConfiguration { ServerConfiguration(baseURL: baseURL, token: token) }

    static func read() throws -> Self? {
        try KeychainStore.connection.read().map { try JSONDecoder().decode(Self.self, from: $0) }
    }

    func save() throws {
        try KeychainStore.connection.write(JSONEncoder().encode(self))
    }
}
