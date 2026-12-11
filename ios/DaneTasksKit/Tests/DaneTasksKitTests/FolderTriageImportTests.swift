import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DaneTasksKit

/// A small in-memory server for folder, list, item, and import requests.
private actor Backend {
    var state: AppState
    var failNextWrite = false
    var importLedger: Set<String> = []
    var importCalls = 0
    var failImportCall: Int?

    init(_ state: AppState) { self.state = state }

    func setState(_ state: AppState) { self.state = state }
    func failWrites() { failNextWrite = true }
    func failImport(on call: Int?) { failImportCall = call }

    func respond(_ request: URLRequest) throws -> (Int, Data) {
        let path = request.url!.path
        if request.httpMethod == "GET" {
            return path.hasSuffix("/healthz") ? (200, Data(#"{"status":"ok","version":"test"}"#.utf8)) : Respond.json(state)
        }
        if failNextWrite {
            failNextWrite = false
            return Respond.error(503, code: "unavailable", message: "Try later")
        }
        let id = request.url!.lastPathComponent
        if path.hasSuffix("/imports/reminders") { return try importReminders(request) }
        if request.httpMethod == "DELETE", path.contains("/folders/") {
            state.removeFolderKeepingLists(id: id)
            return Respond.noContent
        }
        let body = try bodyObject(request)
        if path.contains("/folders/"), let index = state.folders.firstIndex(where: { $0.id == id }) {
            if let rank = body["sort_order"] as? Int { state.folders[index].sortOrder = rank }
            if let name = body["name"] as? String { state.folders[index].name = name }
            return Respond.json(state.folders[index])
        }
        if path.contains("/lists/"), let index = state.lists.firstIndex(where: { $0.id == id }) {
            if let rank = body["sort_order"] as? Int { state.lists[index].sortOrder = rank }
            if body["folder_id"] != nil { state.lists[index].folderID = body["folder_id"] as? String }
            return Respond.json(state.lists[index])
        }
        if path.contains("/items/"), var item = state.item(id: id) {
            if let title = body["title"] as? String { item.title = title }
            if let list = body["list_id"] as? String { item.listID = list }
            if body["section_id"] != nil { item.sectionID = body["section_id"] as? String }
            if let rank = body["sort_order"] as? Int { item.sortOrder = rank }
            state.upsert(item)
            return Respond.json(item)
        }
        return Respond.error(404, code: "not_found", message: "Not found")
    }

    private func importReminders(_ request: URLRequest) throws -> (Int, Data) {
        importCalls += 1
        if importCalls == failImportCall {
            return Respond.error(500, code: "internal", message: "Database is busy")
        }
        let body = try bodyObject(request)
        let installation = body["installation_id"] as! String
        let reminders = (body["reminders"] as! [NSDictionary]).map {
            (id: $0["external_id"] as! String, title: $0["title"] as! String)
        }
        var response = ImportRemindersResponse(imported: 0, skipped: 0, items: [])
        let template = state.items[0]
        for reminder in reminders {
            let key = "\(installation)|\(reminder.id)"
            if importLedger.contains(key) {
                response.skipped += 1
                continue
            }
            importLedger.insert(key)
            let item = edited(template) {
                $0.id = "imported-\(importLedger.count)"
                $0.listID = state.inbox!.id
                $0.sectionID = nil
                $0.title = reminder.title
                $0.completedAt = nil
            }
            state.upsert(item)
            response.items.append(item)
            response.imported += 1
        }
        return Respond.json(response)
    }
}

@MainActor
final class FolderTriageImportTests: XCTestCase {
    private let time = date("2026-12-01T08:00:00Z")

    /// Top level: Groceries(-4), Home folder(-3) [Garden, Kitchen], Work(-2), Empty folder(-1).
    private func fixture() throws -> AppState {
        var state = try Fixture.state()
        state.folders = [
            TaskFolder(id: "home", name: "Home", sortOrder: -3, createdAt: time),
            TaskFolder(id: "empty", name: "Empty", sortOrder: -1, createdAt: time),
        ]
        let groceries = state.lists.firstIndex { $0.id == Fixture.groceriesID }!
        state.lists[groceries].sortOrder = -4
        state.lists += [
            TaskList(id: "garden", name: "Garden", sortOrder: -2, createdAt: time, folderID: "home"),
            TaskList(id: "kitchen", name: "Kitchen", sortOrder: -1, createdAt: time, folderID: "home"),
            TaskList(id: "work", name: "Work", sortOrder: -2, createdAt: time),
        ]
        return state
    }

    private func store(_ state: AppState) -> (TaskStore, MockServer, Backend) {
        let backend = Backend(state)
        let server = MockServer { request in try await backend.respond(request) }
        return (TaskStore(api: server.client, cache: nil, initialState: state), server, backend)
    }

    private func topLevel(_ state: AppState) -> [String] {
        state.sidebarEntries.map(\.entityID)
    }

    // MARK: - Compatibility

    func testLegacyCacheWithoutFoldersLoadsAndKeepsOutbox() throws {
        let directory = makeTemporaryDirectory()
        // The pre-folder format: no `folders`, no `folder_id`.
        let current = try XCTUnwrap(JSONSerialization.jsonObject(with: Fixture.data("state")) as? [String: Any])
        var old = current
        old["folders"] = nil
        old["lists"] = (current["lists"] as! [[String: Any]]).map { list in
            var list = list
            list["folder_id"] = nil
            return list
        }
        let legacyState = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: old), encoding: .utf8))
        XCTAssertFalse(legacyState.contains("folder"))
        try Data(#"{"version":1,"value":\#(legacyState)}"#.utf8)
            .write(to: directory.appendingPathComponent("state.json"))
        let cache = LocalCache(directory: directory)
        let entries = [OutboxEntry(mutation: .complete(itemID: Fixture.milkID), createdAt: time)]
        try cache.saveOutbox(entries)

        let store = TaskStore(api: MockServer().client, cache: cache)

        XCTAssertEqual(store.state.folders, [])
        XCTAssertEqual(store.state.lists.count, 2)
        XCTAssertTrue(store.state.lists.allSatisfy { $0.folderID == nil })
        XCTAssertEqual(store.outbox, entries)
        let reencoded = try jsonObject(APIJSON.makeEncoder().encode(store.state))
        XCTAssertEqual((reencoded["folders"] as? [Any])?.count, 0)
    }

    func testListUpdateSendsFolderOnlyWhenChanged() throws {
        let encoder = APIJSON.makeEncoder()
        XCTAssertEqual(try jsonObject(encoder.encode(ListUpdate(sortOrder: -1))), ["sort_order": -1])
        XCTAssertEqual(try jsonObject(encoder.encode(ListUpdate(folderID: .clear))), ["folder_id": NSNull()])
        XCTAssertEqual(try jsonObject(encoder.encode(ListUpdate(folderID: .set("home")))), ["folder_id": "home"])
        XCTAssertEqual(try jsonObject(encoder.encode(NewList(name: "A", folderID: "home"))), ["name": "A", "folder_id": "home"])
    }

    // MARK: - Ordering

    func testMixedTopLevelOrderFolderMembersAndDestinations() throws {
        var state = try fixture()
        XCTAssertEqual(topLevel(state), [Fixture.groceriesID, "home", "work", "empty"])
        XCTAssertEqual(state.lists(inFolder: "home").map(\.id), ["garden", "kitchen"])
        XCTAssertEqual(state.sortedLists.map(\.id), [Fixture.inboxID, Fixture.groceriesID, "garden", "kitchen", "work"])
        let groups = state.destinationGroups(excluding: Fixture.inboxID)
        XCTAssertEqual(groups.map { $0.folder?.id }, [nil, "home", nil], "empty folders are not offered")
        XCTAssertEqual(groups.map { $0.lists.map(\.id) }, [[Fixture.groceriesID], ["garden", "kitchen"], ["work"]])

        // A list whose folder is gone locally still shows, at the top level.
        state.folders.removeAll { $0.id == "home" }
        XCTAssertEqual(Set(topLevel(state)), [Fixture.groceriesID, "garden", "kitchen", "work", "empty"])
        // An Inbox with a stray folder ID stays pinned and out of folders.
        state.folders.append(TaskFolder(id: "home", name: "Home", sortOrder: -3, createdAt: time))
        let inbox = state.lists.firstIndex { $0.id == Fixture.inboxID }!
        state.lists[inbox].folderID = "home"
        XCTAssertEqual(state.lists(inFolder: "home").map(\.id), ["garden", "kitchen"])
        XCTAssertEqual(state.sortedLists.first?.id, Fixture.inboxID)
    }

    func testMoveListIntoOutOfAndBetweenFolders() async throws {
        let (store, server, backend) = store(try fixture())

        await store.moveList(id: "work", toFolder: "home", before: "kitchen")
        XCTAssertEqual(store.state.lists(inFolder: "home").map(\.id), ["garden", "work", "kitchen"])
        XCTAssertEqual(topLevel(store.state), [Fixture.groceriesID, "home", "empty"])
        XCTAssertEqual(server.calls, ["PATCH /api/lists/garden", "PATCH /api/lists/work"])
        XCTAssertEqual(try bodyObject(server.requests[1]), ["sort_order": -2, "folder_id": "home"])

        await store.moveList(id: "garden", toFolder: nil, before: "home")
        XCTAssertEqual(topLevel(store.state), [Fixture.groceriesID, "garden", "home", "empty"])

        await store.moveList(id: "kitchen", toFolder: "empty")
        XCTAssertEqual(store.state.lists(inFolder: "empty").map(\.id), ["kitchen"])

        await store.moveFolder(id: "empty", before: Fixture.groceriesID)
        XCTAssertEqual(topLevel(store.state), ["empty", Fixture.groceriesID, "garden", "home"])

        let saved = await backend.state
        await store.refresh()
        XCTAssertEqual(store.state.sidebarEntries, saved.sidebarEntries)
        XCTAssertEqual(store.state.sortedLists.map(\.id), [Fixture.inboxID, "kitchen", Fixture.groceriesID, "garden", "work"])
        XCTAssertNil(store.alertMessage)
    }

    func testInboxAndStaleFoldersNeverSendRequests() async throws {
        let state = try fixture()
        let (store, server, _) = store(state)
        await store.moveList(id: Fixture.inboxID, toFolder: "home")
        await store.moveList(id: "work", toFolder: "gone")
        await store.moveList(id: "work", toFolder: nil, before: "missing")
        await store.moveFolder(id: "gone")
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(store.state, state)
        XCTAssertNotNil(store.alertMessage)
    }

    func testFailedListMoveRefreshesToTheSavedState() async throws {
        let (store, server, backend) = store(try fixture())
        await backend.failWrites()
        await store.moveList(id: "work", toFolder: "home")
        let saved = await backend.state
        XCTAssertEqual(store.state, saved)
        XCTAssertEqual(server.requests.map(\.httpMethod), ["PATCH", "GET"])
        XCTAssertTrue(store.alertMessage?.contains("Order not fully saved") == true)
    }

    func testDeleteFolderPutsListsAtItsPlaceAndKeepsContents() async throws {
        var state = try fixture()
        state.items.append(edited(state.items[0]) { $0.id = "garden-task"; $0.listID = "garden"; $0.sectionID = nil })
        let (store, server, _) = store(state)

        await store.deleteFolder(id: "home")

        XCTAssertEqual(topLevel(store.state), [Fixture.groceriesID, "garden", "kitchen", "work", "empty"])
        XCTAssertEqual(store.state.sidebarEntries.map(\.rank.sortOrder), [-5, -4, -3, -2, -1])
        XCTAssertNil(store.state.folder(id: "home"))
        XCTAssertEqual(store.state.item(id: "garden-task")?.listID, "garden")
        XCTAssertEqual(server.calls, ["DELETE /api/folders/home", "GET /api/state"])
    }

    func testFailedFolderDeleteKeepsTheFolder() async throws {
        let state = try fixture()
        let (store, _, backend) = store(state)
        await backend.failWrites()
        await store.deleteFolder(id: "home")
        XCTAssertEqual(store.state, state)
        XCTAssertNotNil(store.alertMessage)
    }

    func testCreateFolderAndListGoLastAtTheTopLevel() async throws {
        let server = MockServer { request in
            let body = try bodyObject(request)
            let rank = body["sort_order"] as! Int
            if request.url!.path.hasSuffix("/folders") {
                return Respond.json(TaskFolder(id: "new-folder", name: "New", sortOrder: rank, createdAt: date("2026-12-01T08:00:00Z")))
            }
            return Respond.json(TaskList(id: "new-list", name: "New", sortOrder: rank, createdAt: date("2026-12-01T08:00:00Z")))
        }
        let store = TaskStore(api: server.client, cache: nil, initialState: try fixture())
        await store.createFolder(name: " New ")
        await store.createList(name: "New")
        XCTAssertEqual(topLevel(store.state).suffix(2), ["new-folder", "new-list"])
        XCTAssertEqual(try bodyObject(server.requests[0]), ["name": "New", "sort_order": 0])
    }

    // MARK: - Inbox triage

    private func inboxState() throws -> AppState {
        var state = try fixture()
        let milk = state.item(id: Fixture.milkID)!
        state.items.append(edited(milk) {
            $0.id = "triage"
            $0.listID = Fixture.inboxID
            $0.sectionID = "old-inbox-section"
            $0.notes = "keep me"
            $0.priority = 2
            $0.dueAt = date("2026-12-12T17:00:00Z")
            $0.remindAt = date("2026-12-12T16:00:00Z")
        })
        return state
    }

    func testInboxItemsAreOneQueueIgnoringOldSections() throws {
        let state = try inboxState()
        XCTAssertTrue(state.inboxItems().contains { $0.id == "triage" })
        XCTAssertEqual(state.inboxItems().map(\.id), state.inboxItems().sorted(by: TaskItem.listOrder).map(\.id))
    }

    func testTitleEditSendsOnlyTheTitleAndKeepsOtherFields() async throws {
        let state = try inboxState()
        let (store, server, _) = store(state)
        let error = await store.saveTitle(itemID: "triage", title: "  Renamed ")
        XCTAssertNil(error)
        XCTAssertEqual(try bodyObject(server.requests[0]), ["title": "Renamed"])
        XCTAssertEqual(store.state.item(id: "triage"), edited(state.item(id: "triage")!) { $0.title = "Renamed" })
    }

    func testFailedTitleEditReturnsErrorAndChangesNothing() async throws {
        let state = try inboxState()
        let (store, _, backend) = store(state)
        await backend.failWrites()
        let error = await store.saveTitle(itemID: "triage", title: "Renamed")
        XCTAssertNotNil(error)
        XCTAssertEqual(store.state, state)
        let empty = await store.saveTitle(itemID: "triage", title: "  ")
        XCTAssertNotNil(empty)
    }

    func testTriageMoveWaitsForTheServerAndKeepsOtherFields() async throws {
        let state = try inboxState()
        let gate = Gate()
        let backend = Backend(state)
        let server = MockServer { request in
            await gate.wait()
            return try await backend.respond(request)
        }
        let store = TaskStore(api: server.client, cache: nil, initialState: state)

        let moving = Task { await store.moveToDestination(itemID: "triage", listID: Fixture.groceriesID, sectionID: Fixture.produceID) }
        await gate.waitForRequest()
        XCTAssertTrue(store.state.inboxItems().contains { $0.id == "triage" }, "stays in Inbox until confirmed")
        await gate.open()
        let error = await moving.value

        XCTAssertNil(error)
        let body = try bodyObject(server.requests[0])
        XCTAssertEqual(body["list_id"] as? String, Fixture.groceriesID)
        XCTAssertEqual(body["section_id"] as? String, Fixture.produceID)
        XCTAssertEqual(Set(body.allKeys as! [String]), ["list_id", "section_id", "sort_order"])
        let moved = try XCTUnwrap(store.state.item(id: "triage"))
        XCTAssertFalse(store.state.inboxItems().contains { $0.id == "triage" })
        XCTAssertEqual(store.state.items(inList: Fixture.groceriesID, section: Fixture.produceID).last?.id, "triage")
        let original = state.item(id: "triage")!
        XCTAssertEqual([moved.notes, "\(moved.priority)"], [original.notes, "\(original.priority)"])
        XCTAssertEqual([moved.dueAt, moved.remindAt], [original.dueAt, original.remindAt])
    }

    func testTriageMoveToListWithoutSectionsSendsNullSection() async throws {
        let (store, server, _) = store(try inboxState())
        let error = await store.moveToDestination(itemID: "triage", listID: "work", sectionID: nil)
        XCTAssertNil(error)
        XCTAssertTrue(try bodyObject(server.requests[0])["section_id"] is NSNull)
        XCTAssertEqual(store.state.item(id: "triage")?.listID, "work")
    }

    func testStaleOrFailedTriageMoveKeepsTheTaskInTheInbox() async throws {
        let state = try inboxState()
        let (store, server, backend) = store(state)

        let stale = await store.moveToDestination(itemID: "triage", listID: "deleted-list", sectionID: nil)
        let wrongSection = await store.moveToDestination(itemID: "triage", listID: "work", sectionID: Fixture.produceID)
        XCTAssertNotNil(stale)
        XCTAssertNotNil(wrongSection)
        XCTAssertTrue(server.requests.isEmpty)

        await backend.failWrites()
        let failed = await store.moveToDestination(itemID: "triage", listID: "work", sectionID: nil)
        XCTAssertNotNil(failed)
        XCTAssertEqual(store.state, state)
        XCTAssertNil(store.alertMessage, "the sheet shows the error instead")
    }

    // MARK: - Reminder conversion

    func testReminderDatesKeepExplicitTimesAndUseNineAMForDateOnly() throws {
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let newYork = TimeZone(identifier: "America/New_York")!

        var timed = DateComponents(year: 2026, month: 12, day: 14, hour: 15, minute: 30)
        timed.timeZone = tokyo
        XCTAssertEqual(ReminderConversion.dueDate(from: timed, defaultTimeZone: newYork), date("2026-12-14T06:30:00Z"))

        var floatingTime = DateComponents(year: 2026, month: 12, day: 14, hour: 15, minute: 30)
        floatingTime.timeZone = nil
        XCTAssertEqual(ReminderConversion.dueDate(from: floatingTime, defaultTimeZone: newYork), date("2026-12-14T20:30:00Z"))

        var dateOnly = DateComponents(year: 2026, month: 12, day: 14)
        dateOnly.timeZone = tokyo
        XCTAssertEqual(ReminderConversion.dueDate(from: dateOnly, defaultTimeZone: newYork), date("2026-12-14T00:00:00Z"))

        let dateOnlyNoZone = DateComponents(year: 2026, month: 7, day: 1)
        XCTAssertEqual(ReminderConversion.dueDate(from: dateOnlyNoZone, defaultTimeZone: newYork), date("2026-07-01T13:00:00Z"))

        XCTAssertNil(ReminderConversion.dueDate(from: nil, defaultTimeZone: newYork))
        XCTAssertNil(ReminderConversion.dueDate(from: DateComponents(hour: 9), defaultTimeZone: newYork))
    }

    func testReminderFieldsAndPriorities() throws {
        XCTAssertEqual((0...9).map(ReminderConversion.priority(fromEventKit:)), [0, 3, 3, 3, 3, 2, 1, 1, 1, 1])
        let utc = TimeZone(identifier: "UTC")!
        let full = ReminderConversion.imported(
            ReminderSnapshot(externalID: "x-1", title: " Pay rent ", notes: "Landlord\n", dueDateComponents: nil, priority: 1),
            defaultTimeZone: utc
        )
        XCTAssertEqual(full, ImportedReminder(externalID: "x-1", title: "Pay rent", notes: "Landlord", dueAt: nil, priority: 3))
        let bare = ReminderConversion.imported(
            ReminderSnapshot(externalID: "x-2", title: "  ", notes: "", dueDateComponents: nil, priority: 0),
            defaultTimeZone: utc
        )
        XCTAssertEqual(bare, ImportedReminder(externalID: "x-2", title: ReminderConversion.untitled))
        let body = try jsonObject(APIJSON.makeEncoder().encode(ImportRemindersRequest(installationID: "install", reminders: [bare])))
        XCTAssertEqual(body, ["installation_id": "install", "reminders": [["external_id": "x-2", "title": "Untitled Reminder"]]])
    }

    // MARK: - Import

    private func reminders(_ count: Int, prefix: String = "r") -> [ImportedReminder] {
        (0..<count).map { ImportedReminder(externalID: "\(prefix)\($0)", title: "Reminder \($0)") }
    }

    func testImportSendsBatchesReportsProgressAndRepeatsSkip() async throws {
        let (store, server, _) = store(try fixture())
        var updates: [ReminderImportProgress] = []

        let result = try await store.importReminders(reminders(250), installationID: "install") { updates.append($0) }

        XCTAssertEqual(result, ReminderImportProgress(total: 250, sent: 250, imported: 250, skipped: 0))
        XCTAssertEqual(updates.map(\.sent), [0, 100, 200, 250])
        XCTAssertEqual(server.calls.filter { $0.contains("imports") }.count, 3)
        XCTAssertEqual(server.calls.first, "GET /healthz")
        XCTAssertEqual(server.calls.last, "GET /api/state")
        XCTAssertEqual(store.state.inboxItems().filter { $0.id.hasPrefix("imported-") }.count, 250)

        let again = try await store.importReminders(reminders(250), installationID: "install")
        XCTAssertEqual(again, ReminderImportProgress(total: 250, sent: 250, imported: 0, skipped: 250))
        XCTAssertEqual(store.state.inboxItems().filter { $0.id.hasPrefix("imported-") }.count, 250)
    }

    func testImportStopsOnFailureAndRetrySkipsSavedBatches() async throws {
        let (store, server, backend) = store(try fixture())
        await backend.failImport(on: 2)

        do {
            _ = try await store.importReminders(reminders(150), installationID: "install")
            XCTFail("expected a failure")
        } catch let failure as ReminderImportFailure {
            XCTAssertEqual(failure.progress, ReminderImportProgress(total: 150, sent: 100, imported: 100, skipped: 0))
            XCTAssertTrue(failure.message.contains("Database is busy"))
        }
        XCTAssertEqual(server.calls.last, "GET /api/state", "refreshes to show the saved batch")
        XCTAssertEqual(store.state.inboxItems().filter { $0.id.hasPrefix("imported-") }.count, 100)

        await backend.failImport(on: nil)
        let retry = try await store.importReminders(reminders(150), installationID: "install")
        XCTAssertEqual(retry, ReminderImportProgress(total: 150, sent: 150, imported: 50, skipped: 100))
        XCTAssertEqual(store.state.inboxItems().filter { $0.id.hasPrefix("imported-") }.count, 150)
    }

    func testImportNeedsALiveConnection() async throws {
        let server = MockServer { _ in throw Respond.offline }
        let store = TaskStore(api: server.client, cache: nil, initialState: try fixture())
        do {
            _ = try await store.importReminders(reminders(3), installationID: "install")
            XCTFail("expected a failure")
        } catch let failure as ReminderImportFailure {
            XCTAssertEqual(failure.progress.sent, 0)
            XCTAssertTrue(failure.message.hasPrefix("Could not reach the server."))
        }
        XCTAssertEqual(server.calls, ["GET /healthz"])
    }
}
