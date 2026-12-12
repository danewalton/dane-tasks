import Foundation
import XCTest
@testable import DaneTasksKit

final class WidgetSnapshotTests: XCTestCase {
    func testTodayRollsOverAtLocalMidnightWithoutReopeningApp() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let before = date("2026-03-09T06:59:59Z") // End of the spring DST day.
        let midnight = before.addingTimeInterval(1)
        let list = TaskList(id: "in", name: "Inbox", createdAt: before)
        func task(_ id: String, due: Date? = nil, remind: Date? = nil, done: Bool = false) -> TaskItem {
            TaskItem(id: id, listID: list.id, title: id, dueAt: due, remindAt: remind,
                     completedAt: done ? before : nil, createdAt: before, updatedAt: before)
        }
        let state = AppState(lists: [list], items: [
            task("later", due: midnight), task("undated"), task("done", due: before, done: true),
            task("overdue", due: before.addingTimeInterval(-3600)), task("reminder", due: midnight, remind: before),
        ], serverTime: before)
        let snapshot = WidgetSnapshot(state: state, connectionID: UUID(), syncedAt: before)
        XCTAssertEqual(snapshot.page(for: .today, at: before, calendar: calendar).rows.map(\.id), ["overdue", "reminder"])
        let next = snapshot.page(for: .today, at: midnight, calendar: calendar)
        XCTAssertEqual(next.rows.map(\.id), ["overdue", "reminder", "later"])
        XCTAssertEqual(next.count, 3)
    }

    func testInboxUsesManualOrderAndFullCountWithoutSharingPrivateFields() throws {
        let now = Date()
        let tasks = (0..<10).map {
            TaskItem(id: "\($0)", listID: "in", title: "Item \($0)", notes: "private notes",
                     rawInput: "private input", sortOrder: -$0, completedAt: $0 == 9 ? now : nil,
                     createdAt: now, updatedAt: now)
        }
        let state = AppState(lists: [TaskList(id: "in", name: "Inbox", createdAt: now)], items: tasks, serverTime: now)
        let data = try JSONEncoder().encode(WidgetSnapshot(state: state, connectionID: UUID(), syncedAt: now))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"))
        let inbox = try JSONDecoder().decode(WidgetSnapshot.self, from: data).page(for: .inbox, at: now)
        XCTAssertEqual(inbox.count, 9)
        XCTAssertEqual(inbox.rows.map(\.id), ["8", "7", "6", "5", "4", "3"])
    }

    @MainActor
    func testWidgetReceivesRefreshOptimisticCompletionAndRollback() async throws {
        let state = try Fixture.state()
        let server = MockServer { request in
            if request.httpMethod == "GET" { return Respond.json(state) }
            return Respond.error(400, code: "rejected", message: "Not saved")
        }
        var changes: [Bool] = []
        let deviceTime = date("2026-12-11T18:00:00Z")
        var refreshTimes: [Date?] = []
        let store = TaskStore(api: server.client, cache: nil, now: { deviceTime }, publishWidgetState: { state, refreshedAt in
            changes.append(state.item(id: Fixture.milkID)?.isCompleted == true)
            refreshTimes.append(refreshedAt)
        })
        await store.refresh()
        let completed = await store.complete(itemID: Fixture.milkID)
        XCTAssertFalse(completed)
        XCTAssertEqual(changes, [false, true, false])
        XCTAssertEqual(refreshTimes, [deviceTime, nil, nil])
    }

    @MainActor
    func testSwitchingConnectionDuringRefreshNeverPublishesOldTasks() async throws {
        let old = try Fixture.state()
        let gate = Gate()
        let server = MockServer { _ in
            await gate.wait()
            return Respond.json(old)
        }
        var published: [AppState] = []
        let store = TaskStore(api: server.client, cache: nil, publishWidgetState: { state, _ in
            published.append(state)
        })
        let refresh = Task { await store.refresh() }
        await gate.waitForRequest()
        store.connectionDidChange()
        server.handler = { _ in Respond.json(AppState.empty) }
        await gate.open()
        await refresh.value
        XCTAssertEqual(published, [.empty])
    }
}
