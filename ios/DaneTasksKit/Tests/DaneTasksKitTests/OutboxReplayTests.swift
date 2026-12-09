import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DaneTasksKit

@MainActor
final class OutboxReplayTests: XCTestCase {
    private let now = date("2026-12-09T20:00:00Z")

    private func makeCache() throws -> LocalCache {
        let directory = makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(directory: directory)
        try cache.saveState(Fixture.state())
        return cache
    }

    private func makeStore(_ server: MockServer, cache: LocalCache) -> TaskStore {
        let now = self.now
        return TaskStore(api: server.client, cache: cache, now: { now })
    }

    /// Queues complete(milk), snooze(dentist), capture while offline.
    private func queueThreeChanges(_ store: TaskStore) async -> String {
        await store.complete(itemID: Fixture.milkID)
        await store.snooze(itemID: Fixture.dentistID, .oneHour)
        let outcome = await store.capture(text: "buy eggs", timeZone: "UTC")
        guard case .queued(_, let placeholderID) = outcome else {
            XCTFail("capture should be queued, got \(outcome)")
            return ""
        }
        return placeholderID
    }

    func testReplaySendsQueuedChangesInOrder() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let store = makeStore(server, cache: try makeCache())
        let placeholderID = await queueThreeChanges(store)
        XCTAssertEqual(store.outbox.count, 3)
        let offlineCalls = server.calls.count

        server.handler = workingServer(now: now)
        let report = await store.replayOutbox()

        XCTAssertEqual(report.sent, 3)
        XCTAssertNil(report.stoppedError)
        XCTAssertEqual(Array(server.calls.dropFirst(offlineCalls)), [
            "POST /api/items/\(Fixture.milkID)/complete",
            "POST /api/items/\(Fixture.dentistID)/snooze",
            "POST /api/capture",
        ])
        XCTAssertEqual(try bodyObject(server.requests[offlineCalls + 1]), ["minutes": 60])
        XCTAssertTrue(store.outbox.isEmpty)
        XCTAssertNil(store.state.item(id: placeholderID), "placeholder is replaced by the real items")
        let captured = try Fixture.decode(CaptureResponse.self, "capture_response")
        XCTAssertNotNil(store.state.item(id: captured.items[0].id))
    }

    func testReplayStopsAtFirstTemporaryFailure() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let cache = try makeCache()
        let store = makeStore(server, cache: cache)
        _ = await queueThreeChanges(store)
        let queued = store.outbox
        let offlineCalls = server.calls.count

        let handler = workingServer(now: now)
        server.handler = { request in
            request.url?.path.hasSuffix("/snooze") == true
                ? Respond.error(503, code: "unavailable", message: "Down for maintenance")
                : try await handler(request)
        }
        let report = await store.replayOutbox()

        XCTAssertEqual(report.sent, 1)
        XCTAssertEqual(report.stoppedError, "Down for maintenance")
        XCTAssertEqual(server.calls.count - offlineCalls, 2, "the capture after the failure is not sent")
        XCTAssertEqual(store.outbox.map(\.id), Array(queued.dropFirst().map(\.id)))
        XCTAssertEqual(store.outbox.first?.attempts, 1)
        XCTAssertEqual(store.outbox.first?.lastError, "Down for maintenance")
        XCTAssertEqual(cache.loadOutbox(), store.outbox)
    }

    func testReplayDropsPermanentFailuresAndContinues() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let store = makeStore(server, cache: try makeCache())
        _ = await queueThreeChanges(store)
        let offlineCalls = server.calls.count

        let handler = workingServer(now: now)
        server.handler = { request in
            request.url?.path.hasSuffix("/complete") == true
                ? Respond.error(404, code: "not_found", message: "Item not found")
                : try await handler(request)
        }
        let report = await store.replayOutbox()

        XCTAssertEqual(report.sent, 2)
        XCTAssertEqual(report.dropped.map(\.mutation), [.complete(itemID: Fixture.milkID)])
        XCTAssertEqual(server.calls.count - offlineCalls, 3)
        XCTAssertTrue(store.outbox.isEmpty)
        XCTAssertNil(store.state.item(id: Fixture.milkID), "the server says the item is gone")
        XCTAssertNotNil(store.alertMessage)
    }

    func testOutboxSurvivesRelaunch() async throws {
        let cache = try makeCache()
        let offline = MockServer { _ in throw Respond.offline }
        var store: TaskStore? = makeStore(offline, cache: cache)
        let placeholderID = await queueThreeChanges(try XCTUnwrap(store))
        let queued = try XCTUnwrap(store?.outbox)
        store = nil

        // A new process reads the same files.
        let server = MockServer(handler: workingServer(now: now))
        let relaunched = makeStore(server, cache: cache)

        XCTAssertEqual(relaunched.outbox, queued)
        XCTAssertEqual(relaunched.state.item(id: Fixture.milkID)?.completedAt, now)
        XCTAssertNotNil(relaunched.state.item(id: placeholderID))
        XCTAssertTrue(server.requests.isEmpty, "loading the cache makes no network calls")

        await relaunched.refresh()

        XCTAssertEqual(server.calls, [
            "POST /api/items/\(Fixture.milkID)/complete",
            "POST /api/items/\(Fixture.dentistID)/snooze",
            "POST /api/capture",
            "GET /api/state",
        ])
        XCTAssertTrue(relaunched.outbox.isEmpty)
        XCTAssertEqual(cache.loadOutbox(), [])
    }

    func testNewChangeWaitsBehindOlderQueuedChanges() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let store = makeStore(server, cache: try makeCache())
        await store.complete(itemID: Fixture.milkID)
        let offlineCalls = server.calls.count

        server.handler = workingServer(now: now)
        await store.snooze(itemID: Fixture.dentistID, .oneHour)

        XCTAssertEqual(Array(server.calls.dropFirst(offlineCalls)), [
            "POST /api/items/\(Fixture.milkID)/complete",
            "POST /api/items/\(Fixture.dentistID)/snooze",
        ])
        XCTAssertTrue(store.outbox.isEmpty)
    }

    func testUndoAfterReplayDeletesTheCreatedItems() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let store = makeStore(server, cache: try makeCache())
        let outcome = await store.capture(text: "buy eggs", timeZone: "UTC")
        server.handler = workingServer(now: now)
        await store.replayOutbox()
        let created = try Fixture.decode(CaptureResponse.self, "capture_response").items

        await store.undoCapture(outcome)

        XCTAssertEqual(Array(server.calls.suffix(created.count)), created.map { "DELETE /api/items/\($0.id)" })
        for item in created {
            XCTAssertNil(store.state.item(id: item.id))
        }
    }
}
