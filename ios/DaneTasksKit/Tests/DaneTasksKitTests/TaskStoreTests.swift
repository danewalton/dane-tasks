import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DaneTasksKit

/// Answers like the real server for the calls the store makes, based on state.json.
func workingServer(now: Date) -> MockServer.Handler {
    { request in
        let state = try Fixture.state()
        let path = request.url?.path ?? ""
        let parts = path.split(separator: "/").map(String.init)
        let method = request.httpMethod ?? ""
        let notFound = Respond.error(404, code: "not_found", message: "Item not found")

        if method == "GET", parts == ["api", "state"] {
            return (200, try Fixture.data("state"))
        }
        if method == "POST", parts == ["api", "capture"] {
            return (201, try Fixture.data("capture_response"))
        }
        if parts.count >= 3, parts[0] == "api", parts[1] == "items" {
            let id = parts[2]
            let action = parts.count == 4 ? parts[3] : nil
            if method == "DELETE", action == nil {
                return Respond.noContent
            }
            guard method == "POST", let item = state.item(id: id) else { return notFound }
            if action == "complete" {
                return Respond.json(edited(item) { $0.completedAt = now; $0.updatedAt = now })
            }
            if action == "snooze" {
                let body = try APIJSON.makeDecoder().decode(SnoozeRequest.self, from: request.httpBody ?? Data())
                return Respond.json(edited(item) { $0.remindAt = body.remindAt(now: now); $0.notifiedAt = nil })
            }
        }
        return Respond.error(400, code: "bad_request", message: "Unexpected \(method) \(path)")
    }
}

@MainActor
final class TaskStoreTests: XCTestCase {
    private let now = date("2026-12-09T20:00:00Z")

    private func makeStore(_ server: MockServer, state: AppState? = nil) throws -> (TaskStore, LocalCache) {
        let directory = makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let cache = LocalCache(directory: directory)
        try cache.saveState(state ?? Fixture.state())
        let now = self.now
        return (TaskStore(api: server.client, cache: cache, now: { now }), cache)
    }

    func testLaunchShowsCachedStateBeforeAnyNetworkCall() throws {
        let server = MockServer { _ in throw Respond.offline }
        let (store, _) = try makeStore(server)

        XCTAssertEqual(store.state, try Fixture.state())
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testRefreshReplacesStateWithServerSnapshot() async throws {
        var stale = try Fixture.state()
        stale.items.removeAll()
        let server = MockServer(handler: workingServer(now: now))
        let (store, cache) = try makeStore(server, state: stale)

        await store.refresh()

        XCTAssertEqual(store.state, try Fixture.state())
        XCTAssertEqual(cache.loadState(), try Fixture.state())
        XCTAssertEqual(store.lastSyncAt, now)
        XCTAssertNil(store.syncError)
    }

    func testSearchResultCanBeEditedWhenItIsNotInCachedState() async throws {
        let item = try XCTUnwrap(Fixture.state().item(id: Fixture.milkID))
        var state = try Fixture.state()
        state.items.removeAll { $0.id == item.id }
        let now = self.now
        let server = MockServer { request in
            XCTAssertEqual(request.httpMethod, "PATCH")
            XCTAssertEqual(request.url?.path, "/api/items/\(item.id)")
            return Respond.json(edited(item) { $0.title = "Updated milk"; $0.updatedAt = now })
        }
        let (store, _) = try makeStore(server, state: state)

        let saved = await store.updateItem(
            id: item.id,
            ItemUpdate(title: "Updated milk"),
            knownItem: item
        )

        XCTAssertTrue(saved)
        XCTAssertEqual(store.state.item(id: item.id)?.title, "Updated milk")
    }

    func testCompleteShowsAtOnceThenTakesServerObject() async throws {
        let gate = Gate()
        let serverTime = date("2026-12-09T20:00:07Z")
        let item = try XCTUnwrap(Fixture.state().item(id: Fixture.milkID))
        let server = MockServer { _ in
            await gate.wait()
            return Respond.json(edited(item) { $0.completedAt = serverTime; $0.updatedAt = serverTime })
        }
        let (store, cache) = try makeStore(server)

        let task = Task { await store.complete(itemID: Fixture.milkID) }
        await gate.waitForRequest()

        // The request is still in flight, but the item already shows as done and is cached.
        XCTAssertEqual(store.state.item(id: Fixture.milkID)?.completedAt, now)
        XCTAssertEqual(cache.loadState()?.item(id: Fixture.milkID)?.completedAt, now)

        await gate.open()
        let completed = await task.value
        XCTAssertTrue(completed)

        XCTAssertEqual(store.state.item(id: Fixture.milkID)?.completedAt, serverTime)
        XCTAssertEqual(server.calls, ["POST /api/items/\(Fixture.milkID)/complete"])
        XCTAssertTrue(store.outbox.isEmpty)
    }

    func testCompleteWhileOfflineIsQueuedAndStaysDone() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let (store, cache) = try makeStore(server)

        await store.complete(itemID: Fixture.milkID)

        XCTAssertEqual(store.state.item(id: Fixture.milkID)?.completedAt, now)
        XCTAssertEqual(store.outbox.map(\.mutation), [.complete(itemID: Fixture.milkID)])
        XCTAssertEqual(store.outbox.first?.attempts, 1)
        XCTAssertEqual(cache.loadOutbox(), store.outbox)
        XCTAssertNil(store.alertMessage)
    }

    func testRecurringCompletionUsesServerSuccessorOnlineAndAfterOfflineReplay() async throws {
        var initial = try Fixture.state()
        let original = edited(try XCTUnwrap(initial.item(id: Fixture.milkID))) { $0.recurrence = .daily }
        initial.upsert(original)
        let completed = edited(original) { $0.completedAt = now }
        let successor = edited(original) { $0.id = "server-next"; $0.dueAt = date("2026-12-10T09:00:00Z") }
        var updated = initial
        updated.upsert(completed)
        updated.upsert(successor)
        let snapshot = updated
        let complete = "POST /api/items/\(original.id)/complete"
        let online: MockServer.Handler = { request in
            MockServer.describe(request) == complete ? Respond.json(completed) : Respond.json(snapshot)
        }

        for offline in [false, true] {
            let server = MockServer(handler: online)
            if offline { server.handler = { _ in throw Respond.offline } }
            let (store, cache) = try makeStore(server, state: initial)
            await store.complete(itemID: original.id)
            if offline {
                XCTAssertEqual(server.calls, [complete])
                XCTAssertEqual(store.state.items.count, initial.items.count, "never invent a successor on the device")
                XCTAssertEqual(cache.loadState()?.item(id: original.id)?.recurrence, .daily)
                XCTAssertEqual(cache.loadOutbox().count, 1)
                server.handler = online
                let relaunched = TaskStore(api: server.client, cache: cache)
                await relaunched.refresh()
                XCTAssertEqual(relaunched.state, snapshot)
            } else {
                XCTAssertEqual(store.state, snapshot)
            }
            XCTAssertEqual(server.calls, (offline ? [complete] : []) + [complete, "GET /api/state"])
            XCTAssertEqual(cache.loadState(), snapshot)
            XCTAssertTrue(cache.loadOutbox().isEmpty)
        }
    }

    func testSuccessorRefreshWaitsForOverlappingEditAndDoesNotReplayCompletionAfterReadFailure() async throws {
        let initial = try Fixture.state()
        let original = try XCTUnwrap(initial.item(id: Fixture.milkID))
        let completed = edited(original) { $0.recurrence = .weekly; $0.completedAt = now }
        let other = try XCTUnwrap(initial.item(id: Fixture.dentistID))
        let gate = Gate()
        let server = MockServer { request in
            switch request.httpMethod {
            case "PATCH":
                await gate.wait()
                return Respond.json(edited(other) { $0.title = "Saved" })
            case "POST": return Respond.json(completed)
            default: throw Respond.offline
            }
        }
        let (store, _) = try makeStore(server, state: initial)
        let edit = Task { await store.updateItem(id: other.id, ItemUpdate(title: "Saved")) }
        await gate.waitForRequest()
        let completion = Task { await store.complete(itemID: original.id) }
        for _ in 0..<10_000 {
            if store.isRefreshing { break }
            await Task.yield()
        }
        XCTAssertTrue(store.isRefreshing)
        XCTAssertFalse(server.calls.contains("GET /api/state"))
        await gate.open()
        _ = await edit.value
        let accepted = await completion.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(server.calls.last, "GET /api/state")
        XCTAssertNotNil(store.syncError)
        XCTAssertEqual(store.state.item(id: original.id), completed)
        XCTAssertTrue(store.outbox.isEmpty, "only the GET failed; don't queue a duplicate completion")
    }

    func testCompleteRejectedByServerRollsBack() async throws {
        let server = MockServer { _ in Respond.error(400, code: "bad_request", message: "Nope") }
        let (store, _) = try makeStore(server)

        await store.complete(itemID: Fixture.milkID)

        XCTAssertNil(store.state.item(id: Fixture.milkID)?.completedAt)
        XCTAssertTrue(store.outbox.isEmpty)
        XCTAssertEqual(store.alertMessage, "Nope")
    }

    func testCompletingAnItemDeletedOnTheServerRemovesIt() async throws {
        let server = MockServer { _ in Respond.error(404, code: "not_found", message: "Item not found") }
        let (store, _) = try makeStore(server)

        await store.complete(itemID: Fixture.milkID)

        XCTAssertNil(store.state.item(id: Fixture.milkID))
        XCTAssertTrue(store.outbox.isEmpty)
    }

    func testMoveToAnotherSectionShowsAtOnceAndSavesInTheBackground() async throws {
        let gate = Gate()
        let item = try XCTUnwrap(Fixture.state().item(id: Fixture.milkID))
        let moved = edited(item) { $0.sectionID = Fixture.produceID; $0.sortOrder = -1 }
        let server = MockServer { _ in
            await gate.wait()
            return Respond.json(moved)
        }
        let (store, _) = try makeStore(server)

        let task = Task { await store.move(itemID: Fixture.milkID, toList: Fixture.groceriesID, section: Fixture.produceID) }
        await gate.waitForRequest()
        XCTAssertEqual(store.state.item(id: Fixture.milkID)?.sectionID, Fixture.produceID)
        XCTAssertTrue(store.isOrganizing)

        await gate.open()
        await task.value

        XCTAssertEqual(store.state.item(id: Fixture.milkID)?.sectionID, Fixture.produceID)
        XCTAssertEqual(store.state.item(id: Fixture.milkID)?.sortOrder, -1)
        XCTAssertFalse(store.isOrganizing)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(MockServer.describe(request), "PATCH /api/items/\(Fixture.milkID)")
        XCTAssertEqual(try bodyObject(request), ["list_id": Fixture.groceriesID, "section_id": Fixture.produceID, "sort_order": -1])
    }

    func testMoveToAnotherListUnsectionedSendsNullSection() async throws {
        let initial = try Fixture.state()
        let server = MockServer { request in
            let id = request.url!.lastPathComponent
            let item = initial.item(id: id)!
            let body = try bodyObject(request)
            return Respond.json(edited(item) {
                $0.listID = Fixture.inboxID
                $0.sectionID = nil
                $0.sortOrder = body["sort_order"] as! Int
            })
        }
        let (store, _) = try makeStore(server)

        await store.move(itemID: Fixture.milkID, toList: Fixture.inboxID, section: nil)

        XCTAssertEqual(store.state.items(inList: Fixture.inboxID, section: nil).map(\.id), [Fixture.dentistID, Fixture.milkID])
        XCTAssertEqual(try bodyObject(XCTUnwrap(server.requests.last)), [
            "list_id": Fixture.inboxID, "section_id": NSNull(), "sort_order": -1,
        ])
    }

    func testFailedMoveRollsBack() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let (store, _) = try makeStore(server)

        await store.move(itemID: Fixture.milkID, toList: Fixture.groceriesID, section: Fixture.produceID)

        XCTAssertEqual(store.state.item(id: Fixture.milkID)?.sectionID, Fixture.dairyID)
        XCTAssertNotNil(store.alertMessage)
        XCTAssertTrue(store.outbox.isEmpty, "moves are not queued")
    }

    func testCaptureAddsServerItems() async throws {
        let server = MockServer(handler: workingServer(now: now))
        let (store, _) = try makeStore(server)

        let outcome = await store.capture(text: "  groceries: eggs; call dentist  ", timeZone: "America/Los_Angeles")

        let expected = try Fixture.decode(CaptureResponse.self, "capture_response")
        XCTAssertEqual(outcome, .created(items: expected.items, warning: nil))
        for item in expected.items {
            XCTAssertEqual(store.state.item(id: item.id), item)
        }
        XCTAssertFalse(store.state.items.contains(where: \.isPlaceholder))
        XCTAssertEqual(try bodyObject(XCTUnwrap(server.requests.first)), [
            "text": "groceries: eggs; call dentist", "timezone": "America/Los_Angeles", "source": "ios",
        ])
    }

    func testCaptureWarningIsReturned() async throws {
        let server = MockServer { _ in (201, try Fixture.data("capture_response_warning")) }
        let (store, _) = try makeStore(server)

        let outcome = await store.capture(text: "anything", timeZone: "UTC")

        guard case .created(let items, let warning) = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(warning, "LLM request timed out; saved to Inbox as-is")
    }

    func testOfflineCaptureShowsPlaceholderAndUndoDropsIt() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let (store, cache) = try makeStore(server)

        let outcome = await store.capture(text: "buy milk", timeZone: "UTC")

        guard case .queued(let entryID, let placeholderID) = outcome else { return XCTFail("got \(outcome)") }
        let placeholder = try XCTUnwrap(store.state.item(id: placeholderID))
        XCTAssertEqual(placeholder.listID, Fixture.inboxID)
        XCTAssertEqual(placeholder.title, "buy milk")
        XCTAssertEqual(store.outbox.map(\.id), [entryID])

        await store.undoCapture(outcome)

        XCTAssertNil(store.state.item(id: placeholderID))
        XCTAssertTrue(store.outbox.isEmpty)
        XCTAssertEqual(cache.loadOutbox(), [])
        XCTAssertEqual(server.calls, ["POST /api/capture"], "undo of a queued capture needs no server call")
    }

    func testUndoCreatedCaptureDeletesEachItem() async throws {
        let server = MockServer(handler: workingServer(now: now))
        let (store, _) = try makeStore(server)
        let outcome = await store.capture(text: "groceries: eggs; call dentist", timeZone: "UTC")
        guard case .created(let items, _) = outcome else { return XCTFail("got \(outcome)") }

        await store.undoCapture(outcome)

        XCTAssertEqual(server.calls, ["POST /api/capture"] + items.map { "DELETE /api/items/\($0.id)" })
        for item in items {
            XCTAssertNil(store.state.item(id: item.id))
        }
    }

    func testRefreshKeepsQueuedChangesOnScreen() async throws {
        // The server is up for reads, but completing keeps failing with 503.
        let server = MockServer { _ in throw Respond.offline }
        let (store, _) = try makeStore(server)
        await store.complete(itemID: Fixture.milkID)
        let handler = workingServer(now: now)
        server.handler = { request in
            request.url?.path.hasSuffix("/complete") == true
                ? Respond.error(503, code: "unavailable", message: "Try later")
                : try await handler(request)
        }

        await store.refresh()

        XCTAssertEqual(Array(server.calls.suffix(2)), ["POST /api/items/\(Fixture.milkID)/complete", "GET /api/state"])
        XCTAssertEqual(store.outbox.count, 1)
        XCTAssertEqual(store.outbox.first?.attempts, 2)
        XCTAssertEqual(store.state.item(id: Fixture.milkID)?.completedAt, now, "snapshot must not undo the queued complete")
    }

    func testNotificationActionQueuesWhenOffline() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let (store, _) = try makeStore(server)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))

        await store.handleReminderAction(.snoozeTomorrow, itemID: Fixture.dentistID, calendar: calendar)

        XCTAssertEqual(store.outbox.map(\.mutation), [
            .snooze(itemID: Fixture.dentistID, request: .until("2026-12-10T09:00:00-08:00")),
        ])
        XCTAssertEqual(store.state.item(id: Fixture.dentistID)?.remindAt, date("2026-12-10T17:00:00Z"))
    }

    func testDeleteRollsBackWhenServerFails() async throws {
        let server = MockServer { _ in Respond.error(500, code: "internal", message: "Boom") }
        let (store, _) = try makeStore(server)

        await store.deleteItem(id: Fixture.milkID)

        XCTAssertNotNil(store.state.item(id: Fixture.milkID))
        XCTAssertEqual(store.alertMessage, "Boom")
    }
}

final class StateQueryTests: XCTestCase {
    func testUnsectionedItemsIncludeItemsWithUnknownSections() throws {
        var state = try Fixture.state()
        state.sections.removeAll { $0.id == Fixture.dairyID }

        // Milk's section is gone locally, so it shows with the unsectioned items.
        XCTAssertEqual(state.items(inList: Fixture.groceriesID, section: nil).map(\.id), [Fixture.milkID])
        XCTAssertEqual(state.items(inList: Fixture.groceriesID, section: nil, includeCompleted: true).map(\.id),
                       [Fixture.milkID, Fixture.coffeeID])
        XCTAssertEqual(state.openCount(listID: Fixture.groceriesID), 1)
    }

    func testTodayIncludesOverdueDueTodayAndRemindersTodayInOrder() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let now = date("2026-12-09T20:00:00Z") // 12:00 PST, Dec 9
        let created = date("2026-12-01T00:00:00Z")
        func item(_ id: String, due: String? = nil, remind: String? = nil, done: Bool = false) -> TaskItem {
            TaskItem(id: id, listID: "L", title: id, dueAt: due.map(date), remindAt: remind.map(date),
                     completedAt: done ? created : nil, createdAt: created, updatedAt: created)
        }
        let state = AppState(items: [
            item("dueTonight", due: "2026-12-10T06:00:00Z"),          // 22:00 PST today
            item("overdue", due: "2026-12-05T17:00:00Z"),
            item("remindToday", remind: "2026-12-09T22:00:00Z"),       // 14:00 PST today
            item("dueTomorrow", due: "2026-12-10T17:00:00Z"),
            item("remindAfterMidnight", remind: "2026-12-10T08:30:00Z"), // 00:30 PST tomorrow
            item("doneToday", due: "2026-12-09T18:00:00Z", done: true),
            item("noDates"),
        ], serverTime: now)

        XCTAssertEqual(state.todayItems(now: now, calendar: calendar).map(\.id),
                       ["overdue", "remindToday", "dueTonight"])
    }
}
