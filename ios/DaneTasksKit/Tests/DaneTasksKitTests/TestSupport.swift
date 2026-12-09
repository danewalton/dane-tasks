import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DaneTasksKit

enum Fixture {
    static func data(_ name: String) throws -> Data {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
            "Missing fixture \(name).json"
        )
        return try Data(contentsOf: url)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try APIJSON.makeDecoder().decode(type, from: data(name))
    }

    static func state() throws -> AppState {
        try decode(AppState.self, "state")
    }

    // IDs from state.json.
    static let inboxID = "01JEZ8K3M4N5P6Q7R8S9T0V1W2"
    static let groceriesID = "01JEZ8K3M4N5P6Q7R8S9T0V1W3"
    static let dairyID = "01JEZ9A1B2C3D4E5F6G7H8J9K0"
    static let produceID = "01JEZ9A1B2C3D4E5F6G7H8J9K1"
    static let dentistID = "01JF0B2C3D4E5F6G7H8J9K0M1N"
    static let milkID = "01JF0B2C3D4E5F6G7H8J9K0M1P"
    static let coffeeID = "01JF0B2C3D4E5F6G7H8J9K0M1Q"
}

/// A fake server: records every request and answers with `handler`.
final class MockServer: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, Data)

    static let baseURL = URL(string: "https://tasks.example.test")!
    static let token = "test-token"

    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private var currentHandler: Handler

    init(handler: @escaping Handler = { _ in (500, Data()) }) {
        currentHandler = handler
    }

    var handler: Handler {
        get { locked { currentHandler } }
        set { locked { currentHandler = newValue } }
    }

    var requests: [URLRequest] { locked { recorded } }

    /// "METHOD /path" for each request, in order.
    var calls: [String] { requests.map(Self.describe) }

    var client: APIClient {
        APIClient(transport: StubTransport { [self] request in
            locked { recorded.append(request) }
            return try await handler(request)
        }, configuration: {
            ServerConfiguration(baseURL: MockServer.baseURL, token: MockServer.token)
        })
    }

    static func describe(_ request: URLRequest) -> String {
        "\(request.httpMethod ?? "?") \(request.url?.path ?? "")"
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

enum Respond {
    static func json<T: Encodable>(_ value: T, status: Int = 200) -> (Int, Data) {
        (status, try! APIJSON.makeEncoder().encode(value))
    }

    static func error(_ status: Int, code: String, message: String) -> (Int, Data) {
        json(APIErrorBody(error: .init(code: code, message: message)), status: status)
    }

    static let noContent = (204, Data())

    static var offline: URLError { URLError(.notConnectedToInternet) }
}

/// Holds a request until the test opens it, so a test can look at the state
/// while the request is still in flight.
actor Gate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiter = $0 }
    }

    var hasWaiter: Bool { waiter != nil }

    /// Returns once a request is parked at the gate.
    nonisolated func waitForRequest() async {
        for _ in 0..<100_000 {
            if await hasWaiter { return }
            await Task.yield()
        }
        XCTFail("no request reached the gate")
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}

func jsonObject(_ data: Data) throws -> NSDictionary {
    try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
}

func bodyObject(_ request: URLRequest) throws -> NSDictionary {
    try jsonObject(XCTUnwrap(request.httpBody, "request has no body"))
}

func date(_ text: String) -> Date {
    guard let value = RFC3339.parse(text) else { fatalError("bad test date \(text)") }
    return value
}

func makeTemporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("DaneTasksKitTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Returns a copy of `item` as the server would after `change`.
func edited(_ item: TaskItem, _ change: (inout TaskItem) -> Void) -> TaskItem {
    var copy = item
    change(&copy)
    return copy
}
