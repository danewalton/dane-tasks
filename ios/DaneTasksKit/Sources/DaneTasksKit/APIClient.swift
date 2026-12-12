import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where the server is and how to authenticate. The app reads the URL from
/// `UserDefaults` and the token from the Keychain.
public struct ServerConfiguration: Hashable, Sendable {
    public var baseURL: URL
    public var token: String

    public init(baseURL: URL, token: String) {
        self.baseURL = baseURL
        self.token = token
    }

    /// Turns user input such as `tasks.example.com/` into `https://tasks.example.com`.
    /// Returns nil when the input cannot be a server URL.
    public static func normalizedBaseURL(from input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            text = "https://" + text
        }
        while text.hasSuffix("/") {
            text.removeLast()
        }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil
        else { return nil }
        return components.url
    }
}

/// Sends one HTTP request. Swap in a stub for tests and SwiftUI previews.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        #if canImport(FoundationNetworking)
        // The async URLSession API is not available everywhere on Linux.
        return try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let http = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), http))
                } else {
                    continuation.resume(throwing: APIError.invalidResponse("Not an HTTP response"))
                }
            }.resume()
        }
        #else
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse("Not an HTTP response")
        }
        return (data, http)
        #endif
    }
}

/// Calls a closure instead of the network. Used by tests and SwiftUI previews.
public struct StubTransport: HTTPTransport {
    public typealias Handler = @Sendable (URLRequest) async throws -> (status: Int, body: Data)

    private let handler: Handler

    public init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = try await handler(request)
        let url = request.url ?? URL(string: "http://stub.invalid")!
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            throw APIError.invalidResponse("Could not build stub response")
        }
        return (body, response)
    }
}

public enum APIError: Error, Hashable, Sendable {
    /// No server URL or token saved yet.
    case notConfigured
    /// The request never got an HTTP response (offline, DNS, timeout, TLS).
    case transport(String)
    /// The server answered with a non-2xx status.
    case server(status: Int, code: String?, message: String?)
    /// The server answered 2xx but the body was not what the contract says.
    case invalidResponse(String)

    /// True when sending the same request again cannot succeed, so a queued
    /// change should be dropped instead of blocking the outbox.
    ///
    /// Auth, timeout, and rate-limit statuses are not permanent: fixing the token
    /// or waiting can make the same request work. A 2xx with an unreadable body
    /// counts as permanent because the server already applied the change and a
    /// retry would apply it twice.
    public var isPermanent: Bool {
        switch self {
        case .notConfigured, .transport:
            false
        case .invalidResponse:
            true
        case .server(let status, _, _):
            (400..<500).contains(status) && ![401, 403, 408, 425, 429].contains(status)
        }
    }

    public var code: String? {
        if case .server(_, let code, _) = self { return code }
        return nil
    }

    public var userMessage: String {
        switch self {
        case .notConfigured:
            "Add the server URL and API token in Settings."
        case .transport(let detail):
            "Can't reach the server. \(detail)"
        case .server(let status, _, let message):
            message ?? "The server returned HTTP \(status)."
        case .invalidResponse(let detail):
            "Unexpected response from the server. \(detail)"
        }
    }
}

extension APIError: LocalizedError {
    public var errorDescription: String? { userMessage }
}

/// Every call in the HTTP API contract.
public protocol TasksAPI: Sendable {
    func health() async throws -> HealthStatus
    func fetchState(includeCompletedSince: Date?) async throws -> AppState
    func searchItems(query: String) async throws -> ItemSearchResponse
    func capture(_ body: CaptureRequest) async throws -> CaptureResponse
    func previewCapture(_ body: CaptureRequest) async throws -> CapturePreviewResponse

    func createFolder(_ body: NewFolder) async throws -> TaskFolder
    func updateFolder(id: String, _ body: FolderUpdate) async throws -> TaskFolder
    /// The server moves the folder's lists to the folder's former top-level place.
    func deleteFolder(id: String) async throws

    func createList(_ body: NewList) async throws -> TaskList
    func updateList(id: String, _ body: ListUpdate) async throws -> TaskList
    func deleteList(id: String) async throws

    func createSection(_ body: NewSection) async throws -> TaskSection
    func updateSection(id: String, _ body: SectionUpdate) async throws -> TaskSection
    func deleteSection(id: String) async throws

    func createItem(_ body: NewItem) async throws -> TaskItem
    func updateItem(id: String, _ body: ItemUpdate) async throws -> TaskItem
    func completeItem(id: String) async throws -> TaskItem
    func snoozeItem(id: String, _ body: SnoozeRequest) async throws -> TaskItem
    func deleteItem(id: String) async throws

    func fetchSubtasks(itemID: String) async throws -> [Subtask]
    func createSubtask(itemID: String, title: String) async throws -> Subtask
    func updateSubtask(itemID: String, id: String, _ body: SubtaskUpdate) async throws -> Subtask
    func deleteSubtask(itemID: String, id: String) async throws

    func registerDevice(_ body: DeviceRegistration) async throws
    func unregisterDevice(token: String) async throws
    func sendTestPush() async throws -> TestPushResult

    func importReminders(_ body: ImportRemindersRequest) async throws -> ImportRemindersResponse
}

extension TasksAPI {
    public func fetchState() async throws -> AppState {
        try await fetchState(includeCompletedSince: nil)
    }
}

public struct APIClient: TasksAPI {
    public typealias ConfigurationProvider = @Sendable () -> ServerConfiguration?

    private let transport: any HTTPTransport
    private let configuration: ConfigurationProvider

    /// `configuration` is read on every request so Settings changes apply at once.
    public init(transport: any HTTPTransport = URLSessionTransport(), configuration: @escaping ConfigurationProvider) {
        self.transport = transport
        self.configuration = configuration
    }

    public func health() async throws -> HealthStatus {
        try await call("GET", ["healthz"])
    }

    public func fetchState(includeCompletedSince: Date? = nil) async throws -> AppState {
        let query = includeCompletedSince.map {
            [URLQueryItem(name: "include_completed_since", value: RFC3339.string(from: $0))]
        } ?? []
        return try await call("GET", ["api", "state"], query: query)
    }

    public func capture(_ body: CaptureRequest) async throws -> CaptureResponse {
        try await call("POST", ["api", "capture"], body: body)
    }

    public func previewCapture(_ body: CaptureRequest) async throws -> CapturePreviewResponse {
        try await call("POST", ["api", "capture", "preview"], body: body)
    }

    public func searchItems(query: String) async throws -> ItemSearchResponse {
        try await call("GET", ["api", "items"], query: [
            URLQueryItem(name: "q", value: query.trimmingCharacters(in: .whitespacesAndNewlines)),
        ])
    }

    public func createFolder(_ body: NewFolder) async throws -> TaskFolder {
        try await call("POST", ["api", "folders"], body: body)
    }

    public func updateFolder(id: String, _ body: FolderUpdate) async throws -> TaskFolder {
        try await call("PATCH", ["api", "folders", id], body: body)
    }

    public func deleteFolder(id: String) async throws {
        try await callWithoutResult("DELETE", ["api", "folders", id])
    }

    public func importReminders(_ body: ImportRemindersRequest) async throws -> ImportRemindersResponse {
        try await call("POST", ["api", "imports", "reminders"], body: body)
    }

    public func createList(_ body: NewList) async throws -> TaskList {
        try await call("POST", ["api", "lists"], body: body)
    }

    public func updateList(id: String, _ body: ListUpdate) async throws -> TaskList {
        try await call("PATCH", ["api", "lists", id], body: body)
    }

    public func deleteList(id: String) async throws {
        try await callWithoutResult("DELETE", ["api", "lists", id])
    }

    public func createSection(_ body: NewSection) async throws -> TaskSection {
        try await call("POST", ["api", "sections"], body: body)
    }

    public func updateSection(id: String, _ body: SectionUpdate) async throws -> TaskSection {
        try await call("PATCH", ["api", "sections", id], body: body)
    }

    public func deleteSection(id: String) async throws {
        try await callWithoutResult("DELETE", ["api", "sections", id])
    }

    public func createItem(_ body: NewItem) async throws -> TaskItem {
        try await call("POST", ["api", "items"], body: body)
    }

    public func updateItem(id: String, _ body: ItemUpdate) async throws -> TaskItem {
        try await call("PATCH", ["api", "items", id], body: body)
    }

    public func completeItem(id: String) async throws -> TaskItem {
        try await call("POST", ["api", "items", id, "complete"])
    }

    public func snoozeItem(id: String, _ body: SnoozeRequest) async throws -> TaskItem {
        try await call("POST", ["api", "items", id, "snooze"], body: body)
    }

    public func deleteItem(id: String) async throws {
        try await callWithoutResult("DELETE", ["api", "items", id])
    }

    public func fetchSubtasks(itemID: String) async throws -> [Subtask] {
        try await call("GET", ["api", "items", itemID, "subtasks"])
    }

    public func createSubtask(itemID: String, title: String) async throws -> Subtask {
        try await call("POST", ["api", "items", itemID, "subtasks"], body: ["title": title])
    }

    public func updateSubtask(itemID: String, id: String, _ body: SubtaskUpdate) async throws -> Subtask {
        try await call("PATCH", ["api", "items", itemID, "subtasks", id], body: body)
    }

    public func deleteSubtask(itemID: String, id: String) async throws {
        try await callWithoutResult("DELETE", ["api", "items", itemID, "subtasks", id])
    }

    public func registerDevice(_ body: DeviceRegistration) async throws {
        try await callWithoutResult("POST", ["api", "devices"], body: body)
    }

    public func unregisterDevice(token: String) async throws {
        try await callWithoutResult("DELETE", ["api", "devices", token])
    }

    public func sendTestPush() async throws -> TestPushResult {
        try await call("POST", ["api", "devices", "test-push"])
    }

    // MARK: - Plumbing

    private struct NoBody: Encodable {}

    private func call<Response: Decodable>(
        _ method: String,
        _ path: [String],
        query: [URLQueryItem] = []
    ) async throws -> Response {
        try await call(method, path, query: query, body: Optional<NoBody>.none)
    }

    private func call<Response: Decodable, Body: Encodable>(
        _ method: String,
        _ path: [String],
        query: [URLQueryItem] = [],
        body: Body?
    ) async throws -> Response {
        let data = try await send(method, path, query: query, body: body)
        do {
            return try APIJSON.makeDecoder().decode(Response.self, from: data)
        } catch {
            throw APIError.invalidResponse(String(describing: error))
        }
    }

    private func callWithoutResult(_ method: String, _ path: [String]) async throws {
        _ = try await send(method, path, query: [], body: Optional<NoBody>.none)
    }

    private func callWithoutResult<Body: Encodable>(_ method: String, _ path: [String], body: Body) async throws {
        _ = try await send(method, path, query: [], body: body)
    }

    private func send<Body: Encodable>(
        _ method: String,
        _ path: [String],
        query: [URLQueryItem],
        body: Body?
    ) async throws -> Data {
        let request = try makeRequest(method, path, query: query, body: body)
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.transport(error.localizedDescription)
        }
        guard (200..<300).contains(response.statusCode) else {
            let detail = try? APIJSON.makeDecoder().decode(APIErrorBody.self, from: data)
            throw APIError.server(status: response.statusCode, code: detail?.error.code, message: detail?.error.message)
        }
        return data
    }

    func makeRequest<Body: Encodable>(
        _ method: String,
        _ path: [String],
        query: [URLQueryItem],
        body: Body?
    ) throws -> URLRequest {
        guard let config = configuration() else { throw APIError.notConfigured }
        var url = config.baseURL
        for component in path {
            url.appendPathComponent(component)
        }
        if !query.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = query
            // Form-style query parsing treats a literal "+" as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            url = components.url ?? url
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try APIJSON.makeEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }
}
