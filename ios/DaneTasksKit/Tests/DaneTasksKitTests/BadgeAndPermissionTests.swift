import Foundation
import XCTest
@testable import DaneTasksKit

@MainActor
final class BadgeAndPermissionTests: XCTestCase {
    private let now = date("2026-12-10T20:00:00Z")

    func testPermissionPolicyNeverPromptsOnLaunchAndReregistersAllowed() {
        XCTAssertEqual(NotificationRegistrationPolicy.action(authorization: .notDetermined, allowPrompt: false), .none)
        XCTAssertEqual(NotificationRegistrationPolicy.action(authorization: .notDetermined, allowPrompt: true), .requestPermission)
        for allowPrompt in [false, true] {
            XCTAssertEqual(NotificationRegistrationPolicy.action(authorization: .allowed, allowPrompt: allowPrompt), .register)
            XCTAssertEqual(NotificationRegistrationPolicy.action(authorization: .denied, allowPrompt: allowPrompt), .none)
        }
    }

    func testBadgeCountsDueDatesNotRemindersWithLocalDayBoundary() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        var state = try Fixture.state()
        let template = state.items[0]
        let dates: [Date?] = [
            date("2026-12-01T10:00:00Z"), // overdue
            date("2026-12-11T07:59:59Z"), // today in LA, tomorrow in UTC
            date("2026-12-11T08:00:00Z"), // next local midnight: excluded
            nil,
            now,
        ]
        state.items = dates.enumerated().map { index, due in
            edited(template) {
                $0.id = "\(index)"
                $0.dueAt = due
                $0.remindAt = now
                $0.completedAt = index == 4 ? now : nil
            }
        }
        state.items.append(state.items[0])
        XCTAssertEqual(state.dueBadgeCount(now: now, calendar: calendar), 2)
    }

    func testBadgeIgnoresCacheUntilRefreshThenTracksOfflineCompletionAndOverlay() async throws {
        let now = self.now
        var state = try Fixture.state()
        state.items = [edited(state.items[0]) { $0.dueAt = now.addingTimeInterval(-3600); $0.completedAt = nil }]
        let snapshot = state
        let server = MockServer { _ in Respond.json(snapshot) }
        var writes: [Int] = []
        let updater = BadgeUpdater { writes.append($0) }
        let store = TaskStore(api: server.client, cache: nil, initialState: state, now: { now }, badgeUpdater: updater)
        XCTAssertNil(store.badgeCount)
        XCTAssertTrue(writes.isEmpty)

        await store.refresh()
        await store.waitForBadgeUpdates()
        XCTAssertEqual(store.badgeCount, 1)
        XCTAssertEqual(writes.last, 1)

        server.handler = { _ in throw Respond.offline }
        await store.handleReminderAction(.complete, itemID: state.items[0].id)
        await updater.waitForUpdates()
        XCTAssertEqual(store.badgeCount, 0)
        XCTAssertEqual(writes.last, 0)
        XCTAssertEqual(store.outbox.count, 1)
        XCTAssertNotNil(store.syncError)

        // Replay still fails, but GET succeeds with the server's still-open item.
        server.handler = { request in
            if request.httpMethod == "GET" { return Respond.json(snapshot) }
            throw Respond.offline
        }
        await store.refresh()
        await updater.waitForUpdates()
        XCTAssertEqual(store.badgeCount, 0)
        XCTAssertEqual(writes.last, 0)
        XCTAssertTrue(store.state.items[0].isCompleted)
        XCTAssertNotNil(store.syncError)
    }

    func testBadgeTracksEditsReopenDeleteAndRollback() async throws {
        var state = try Fixture.state()
        state.items = [edited(state.items[0]) { $0.dueAt = nil; $0.completedAt = nil }]
        let initial = state
        let now = self.now
        let server = MockServer { _ in Respond.json(initial) }
        let store = TaskStore(api: server.client, cache: nil, now: { now })
        await store.refresh()
        XCTAssertEqual(store.badgeCount, 0)

        let due = edited(state.items[0]) { $0.dueAt = now }
        server.handler = { _ in Respond.json(due) }
        await store.updateItem(id: due.id, ItemUpdate(dueAt: .set(now)))
        XCTAssertEqual(store.badgeCount, 1)

        server.handler = { _ in Respond.error(400, code: "invalid_request", message: "Rejected") }
        await store.complete(itemID: due.id)
        XCTAssertEqual(store.badgeCount, 1)
        XCTAssertEqual(store.alertMessage, "Rejected")

        let completed = edited(due) { $0.completedAt = now }
        server.handler = { _ in Respond.json(completed) }
        await store.complete(itemID: due.id)
        XCTAssertEqual(store.badgeCount, 0)
        server.handler = { _ in Respond.json(due) }
        await store.setCompleted(false, itemID: due.id)
        XCTAssertEqual(store.badgeCount, 1)
        server.handler = { _ in Respond.noContent }
        await store.deleteItem(id: due.id)
        XCTAssertEqual(store.badgeCount, 0)
    }

    func testBadgeWritesAreSerializedAndErrorsSurfaced() async {
        let gate = Gate()
        var writes: [Int] = []
        var errors = 0
        let updater = BadgeUpdater { count in
            writes.append(count)
            if count == 3 { await gate.wait(); throw Respond.offline }
        }
        updater.onError = { _ in errors += 1 }
        updater.setCount(3)
        await gate.waitForRequest()
        updater.setCount(2)
        updater.setCount(0)
        await gate.open()
        await updater.waitForUpdates()
        XCTAssertEqual(writes, [3, 0])
        XCTAssertEqual(errors, 1)
    }

    func testCaptureSnoozeUndoAndListDeletionKeepAbsoluteCount() async throws {
        let now = self.now
        var state = try Fixture.state()
        state.items = [edited(state.items[0]) {
            $0.listID = Fixture.groceriesID
            $0.dueAt = now
            $0.completedAt = nil
        }]
        let snapshot = state
        let captured = edited(state.items[0]) { $0.id = "captured"; $0.title = "New task" }
        let server = MockServer { request in
            switch MockServer.describe(request) {
            case "GET /api/state":
                return Respond.json(snapshot)
            case "POST /api/capture":
                return Respond.json(CaptureResponse(items: [captured]), status: 201)
            case "POST /api/items/\(snapshot.items[0].id)/snooze":
                return Respond.json(edited(snapshot.items[0]) { $0.remindAt = now.addingTimeInterval(3600) })
            default:
                return Respond.noContent
            }
        }
        let store = TaskStore(api: server.client, cache: nil, now: { now })
        await store.refresh()
        XCTAssertEqual(store.badgeCount, 1)
        let outcome = await store.capture(text: "New task due today", timeZone: "America/Los_Angeles")
        XCTAssertEqual(store.badgeCount, 2)
        await store.snooze(itemID: snapshot.items[0].id, .oneHour)
        XCTAssertEqual(store.badgeCount, 2)
        await store.undoCapture(outcome)
        XCTAssertEqual(store.badgeCount, 1)
        await store.deleteList(id: Fixture.groceriesID)
        XCTAssertEqual(store.badgeCount, 0)
    }

    func testRefreshCannotRestoreTaskWhileCompletionIsInFlight() async throws {
        let now = self.now
        var state = try Fixture.state()
        state.items = [edited(state.items[0]) { $0.dueAt = now; $0.completedAt = nil }]
        let snapshot = state
        let gate = Gate()
        let server = MockServer { request in
            if request.httpMethod == "GET" { return Respond.json(snapshot) }
            await gate.wait()
            return Respond.json(edited(snapshot.items[0]) { $0.completedAt = now })
        }
        let store = TaskStore(api: server.client, cache: nil, now: { now })
        await store.refresh()
        let completing = Task { await store.complete(itemID: snapshot.items[0].id) }
        await gate.waitForRequest()
        XCTAssertEqual(store.badgeCount, 0)
        await store.refresh()
        XCTAssertEqual(store.badgeCount, 0)
        XCTAssertTrue(store.state.items[0].isCompleted)
        await gate.open()
        _ = await completing.value
        XCTAssertEqual(store.badgeCount, 0)
    }
}
