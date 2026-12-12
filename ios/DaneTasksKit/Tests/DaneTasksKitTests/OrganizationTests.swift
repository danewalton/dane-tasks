import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DaneTasksKit

private actor OrganizationServer {
    var state: AppState
    let failPatch: Int?
    let offlineRefresh: Bool
    var patchCount = 0

    init(_ state: AppState, failPatch: Int? = nil, offlineRefresh: Bool = false) {
        self.state = state
        self.failPatch = failPatch
        self.offlineRefresh = offlineRefresh
    }

    func respond(_ request: URLRequest) throws -> (Int, Data) {
        if request.httpMethod == "GET" {
            if offlineRefresh { throw Respond.offline }
            return Respond.json(state)
        }
        patchCount += 1
        if patchCount == failPatch {
            return Respond.error(503, code: "unavailable", message: "Try later")
        }
        let id = request.url!.lastPathComponent
        let body = try bodyObject(request)
        if request.url!.path.contains("/items/"), var item = state.item(id: id) {
            if let rank = body["sort_order"] as? Int { item.sortOrder = rank }
            if let list = body["list_id"] as? String { item.listID = list }
            if body["section_id"] != nil { item.sectionID = body["section_id"] as? String }
            state.upsert(item)
            return Respond.json(item)
        }
        let index = state.lists.firstIndex { $0.id == id }!
        state.lists[index].sortOrder = body["sort_order"] as! Int
        return Respond.json(state.lists[index])
    }
}

@MainActor
final class OrganizationTests: XCTestCase {
    private func fixture() throws -> AppState {
        var state = try Fixture.state()
        let time = date("2026-12-01T08:10:00Z")
        state.lists.append(TaskList(id: "work", name: "Work", createdAt: time))
        let milk = state.item(id: Fixture.milkID)!
        state.items = ["a", "b", "c"].map { id in
            var item = milk
            item.id = id
            item.title = id
            item.sectionID = nil
            return item
        } + [edited(milk) { $0.id = "done"; $0.sectionID = nil; $0.completedAt = time }]
        return state
    }

    private func store(_ state: AppState, failPatch: Int? = nil, offlineRefresh: Bool = false) -> (TaskStore, MockServer, OrganizationServer) {
        let backend = OrganizationServer(state, failPatch: failPatch, offlineRefresh: offlineRefresh)
        let server = MockServer { request in try await backend.respond(request) }
        return (TaskStore(api: server.client, cache: nil, initialState: state), server, backend)
    }

    func testReorderNormalizesEqualRanksAndSurvivesRefreshWithoutChangingTodayDates() async throws {
        var state = try fixture()
        state.items[0].dueAt = date("2026-12-09T08:00:00Z")
        state.items[2].dueAt = date("2026-12-09T09:00:00Z")
        let (store, server, _) = store(state)

        await store.move(itemID: "c", toList: Fixture.groceriesID, section: nil, before: "a")
        await store.refresh()

        XCTAssertEqual(store.state.items(inList: Fixture.groceriesID, section: nil).map(\.id), ["c", "a", "b"])
        XCTAssertEqual(store.state.item(id: "done"), state.item(id: "done"))
        XCTAssertEqual(store.state.todayItems(now: date("2026-12-09T12:00:00Z"), calendar: Calendar(identifier: .gregorian)).map(\.id), ["a", "c"])
        XCTAssertEqual(try server.requests.filter { $0.httpMethod == "PATCH" }.map { try bodyObject($0) },
                       [["sort_order": -3], ["sort_order": -2], ["sort_order": -1]])
        await store.move(itemID: "c", toList: Fixture.groceriesID, section: nil, before: "a")
        XCTAssertEqual(server.requests.filter { $0.httpMethod == "PATCH" }.count, 3, "adjacent drops are no-ops")
        await store.move(itemID: "c", toList: Fixture.groceriesID, section: nil)
        XCTAssertEqual(store.state.items(inList: Fixture.groceriesID, section: nil).map(\.id), ["a", "b", "c"])
    }

    func testCrossListEmptySectionAndUnsectionedDropsPersistPlacement() async throws {
        let state = try fixture()
        let (store, server, _) = store(state)
        await store.move(itemID: "a", toList: Fixture.groceriesID, section: Fixture.produceID)
        XCTAssertEqual(store.state.item(id: "a")?.sectionID, Fixture.produceID)
        await store.move(itemID: "a", toList: "work", section: nil)
        await store.refresh()
        XCTAssertEqual(store.state.item(id: "a")?.listID, "work")
        XCTAssertNil(store.state.item(id: "a")?.sectionID)
        XCTAssertEqual(try bodyObject(server.requests[1]), ["list_id": "work", "section_id": NSNull(), "sort_order": -1])
        XCTAssertEqual(store.state.item(id: "a")?.remindAt, state.item(id: "a")?.remindAt)
    }

    func testCustomListReorderPinsInboxAndPersists() async throws {
        let state = try fixture()
        let (store, server, _) = store(state)
        await store.reorderList(id: Fixture.groceriesID, before: "work")
        await store.refresh()
        XCTAssertEqual(store.state.sortedLists.map(\.id), [Fixture.inboxID, Fixture.groceriesID, "work"])
        XCTAssertEqual(try bodyObject(server.requests[0]), ["sort_order": -2])
        XCTAssertEqual(try bodyObject(server.requests[1]), ["sort_order": -1])
        let count = server.requests.count
        await store.reorderList(id: Fixture.inboxID, before: "work")
        XCTAssertEqual(server.requests.count, count)
        XCTAssertNotNil(store.alertMessage)
        await store.reorderList(id: Fixture.groceriesID)
        XCTAssertEqual(store.state.sortedLists.map(\.id), [Fixture.inboxID, "work", Fixture.groceriesID])
    }

    func testPartialFailureStopsAndReconcilesConfirmedWrites() async throws {
        let state = try fixture()
        let (store, server, backend) = store(state, failPatch: 2)
        await store.move(itemID: "c", toList: Fixture.groceriesID, section: nil, before: "a")
        let saved = await backend.state
        XCTAssertEqual(store.state, saved)
        XCTAssertEqual(store.state.item(id: "c")?.sortOrder, -3)
        XCTAssertEqual(server.requests.map(\.httpMethod), ["PATCH", "PATCH", "GET"])
        XCTAssertTrue(store.alertMessage?.contains("Showing the saved state") == true)
        XCTAssertFalse(store.isOrganizing)
    }

    func testFailedReloadBlocksFurtherOrderingAndPreservesOfflineQueue() async throws {
        let state = try fixture()
        let (store, server, _) = store(state, failPatch: 1, offlineRefresh: true)
        await store.move(itemID: "c", toList: Fixture.groceriesID, section: nil, before: "a")
        XCTAssertEqual(store.state, state)
        XCTAssertTrue(store.alertMessage?.contains("Refresh before organizing") == true)
        let count = server.requests.count
        await store.reorderList(id: Fixture.groceriesID, before: "work")
        XCTAssertEqual(server.requests.count, count)
        XCTAssertTrue(store.outbox.isEmpty)
        server.handler = { _ in throw Respond.offline }
        await store.complete(itemID: "a")
        XCTAssertEqual(store.outbox.map(\.mutation), [.complete(itemID: "a")])
        XCTAssertTrue(store.state.item(id: "a")!.isCompleted)
    }

    func testInvalidDestinationsAndPlaceholdersNeverSendPatches() async throws {
        var state = try fixture()
        let placeholder = edited(state.items[0]) { $0.id = TaskItem.placeholderPrefix + "test" }
        state.items.append(placeholder)
        let (store, server, _) = store(state)
        await store.move(itemID: "a", toList: "work", section: Fixture.dairyID)
        await store.move(itemID: "a", toList: Fixture.groceriesID, section: nil, before: "missing")
        await store.move(itemID: placeholder.id, toList: "work", section: nil)
        await store.reorderList(id: "work", before: Fixture.inboxID)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(store.state, state)
        XCTAssertNotNil(store.alertMessage)
    }

    func testOrderingSerializesDropsAndDefersOtherEdits() async throws {
        let state = try fixture()
        let gate = Gate()
        let server = MockServer { request in
            if request.httpMethod == "PATCH" {
                await gate.wait()
                let id = request.url!.lastPathComponent
                let rank = try bodyObject(request)["sort_order"] as! Int
                return Respond.json(edited(state.item(id: id)!) { $0.sortOrder = rank })
            }
            return Respond.json(edited(state.item(id: "a")!) { $0.completedAt = Date(); $0.sortOrder = -2 })
        }
        let store = TaskStore(api: server.client, cache: nil, initialState: state)
        let ordering = Task { await store.move(itemID: "c", toList: Fixture.groceriesID, section: nil, before: "a") }
        await gate.waitForRequest()
        XCTAssertEqual(store.state.items(inList: Fixture.groceriesID, section: nil).map(\.id), ["c", "a", "b"], "shown before it is saved")
        // A second drop is accepted while the first is saving, and shown at once.
        XCTAssertEqual(store.beginMove(itemID: "c", toList: Fixture.groceriesID, section: nil), .applied)
        XCTAssertEqual(store.state.items(inList: Fixture.groceriesID, section: nil).map(\.id), ["a", "b", "c"])
        XCTAssertEqual(server.requests.count, 1, "saves go out one at a time")
        let completing = Task { await store.complete(itemID: "a") }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(server.requests.count, 1, "other writes wait for ordering to finish")
        await gate.open()
        await ordering.value
        _ = await completing.value
        XCTAssertEqual(server.requests.map(\.httpMethod), Array(repeating: "PATCH", count: 6) + ["POST"])
        XCTAssertTrue(store.state.item(id: "a")!.isCompleted)
        XCTAssertEqual(store.state.item(id: "a")?.sortOrder, -2)
    }

    func testDropIsShownBeforeItIsSavedAndUndoneExactlyWhenSavingFails() async throws {
        let state = try fixture()
        let gate = Gate()
        let server = MockServer { request in
            if request.httpMethod == "PATCH" {
                await gate.wait()
                return Respond.error(503, code: "unavailable", message: "Try later")
            }
            return Respond.json(state)
        }
        let store = TaskStore(api: server.client, cache: nil, initialState: state)
        XCTAssertEqual(store.beginMove(itemID: "c", toList: "work", section: nil), .applied)
        XCTAssertEqual(store.state.item(id: "c")?.listID, "work")
        XCTAssertTrue(store.isOrganizing)
        XCTAssertEqual(store.beginMove(itemID: "c", toList: "work", section: nil), .unchanged)
        await gate.waitForRequest()
        await gate.open()
        await store.waitUntilOrganized()
        XCTAssertEqual(store.state, state, "unsaved drops are undone")
        XCTAssertTrue(store.alertMessage?.contains("Showing the saved state") == true)
        XCTAssertFalse(store.isOrganizing)
    }

    func testCompletedItemsReorderIndependentlyAndRecoveryRefreshUnblocksOrdering() async throws {
        var state = try fixture()
        state.items.append(edited(state.item(id: "done")!) { $0.id = "done2" })
        let (store, server, backend) = store(state, failPatch: 1, offlineRefresh: true)
        await store.move(itemID: "done2", toList: Fixture.groceriesID, section: nil, before: "done")
        XCTAssertNotNil(store.alertMessage)
        let snapshot = state
        server.handler = { request in
            if request.httpMethod == "GET" { return Respond.json(snapshot) }
            return try await backend.respond(request)
        }
        await store.refresh()
        await store.move(itemID: "done2", toList: Fixture.groceriesID, section: nil, before: "done")
        XCTAssertEqual(store.state.items(inList: Fixture.groceriesID, section: nil, includeCompleted: true)
            .filter(\.isCompleted).map(\.id), ["done2", "done"])
        for id in ["a", "b", "c"] { XCTAssertEqual(store.state.item(id: id), state.item(id: id)) }
    }

    func testReorderedCompletedItemsStayAfterOpenItemsAcrossRefresh() async throws {
        var state = try fixture()
        state.items.append(edited(state.item(id: "done")!) { $0.id = "done2" })
        let (store, _, _) = store(state)

        await store.move(itemID: "done2", toList: Fixture.groceriesID, section: nil, before: "done")
        await store.refresh()

        XCTAssertEqual(store.state.items(inList: Fixture.groceriesID, section: nil, includeCompleted: true)
            .map(\.id), ["a", "b", "c", "done2", "done"])
    }

    func testSectionDeletionBlocksOrderingUntilItFinishes() async throws {
        let state = try fixture()
        let gate = Gate()
        let server = MockServer { _ in
            await gate.wait()
            return (204, Data())
        }
        let store = TaskStore(api: server.client, cache: nil, initialState: state)
        let deleting = Task { await store.deleteSection(id: Fixture.dairyID) }
        await gate.waitForRequest()

        await store.move(itemID: "c", toList: Fixture.groceriesID, section: nil, before: "a")

        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(server.requests.first?.httpMethod, "DELETE")
        XCTAssertTrue(store.alertMessage?.contains("Wait") == true)
        await gate.open()
        await deleting.value
    }
}
