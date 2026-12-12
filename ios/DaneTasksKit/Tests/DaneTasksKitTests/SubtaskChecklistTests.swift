import Foundation
import XCTest
@testable import DaneTasksKit

@MainActor
final class SubtaskChecklistTests: XCTestCase {
    func testChecklistUsesParentScopedRoutesAndOnlyPatchesChangedField() async throws {
        let first = Subtask(id: "one", title: "First", completed: true)
        let second = Subtask(id: "two", title: "Second", completed: false)
        let path = "/api/items/parent/subtasks"
        let server = MockServer { request in
            switch MockServer.describe(request) {
            case "GET \(path)": return Respond.json([first])
            case "POST \(path)":
                XCTAssertEqual(try bodyObject(request), ["title": "Second"])
                return Respond.json(second, status: 201)
            case "PATCH \(path)/two":
                XCTAssertEqual(try bodyObject(request), ["title": "Updated"])
                return Respond.json(Subtask(id: "two", title: "Updated", completed: false))
            case "PATCH \(path)/one":
                XCTAssertEqual(try bodyObject(request), ["completed": false])
                return Respond.json(Subtask(id: "one", title: "First", completed: false))
            case "DELETE \(path)/two": return Respond.noContent
            default: return Respond.error(404, code: "not_found", message: "Wrong route")
            }
        }
        let checklist = SubtaskChecklist(itemID: "parent", api: server.client)
        await checklist.load()
        await checklist.add(title: " \nSecond  ")
        XCTAssertEqual(checklist.rows, [first, second])
        await checklist.rename(id: "two", title: "Updated")
        await checklist.setCompleted(false, id: "one")
        XCTAssertEqual(checklist.rows?.map(\.title), ["First", "Updated"])
        XCTAssertEqual(checklist.rows?.map(\.completed), [false, false])
        await checklist.delete(id: "two")
        XCTAssertEqual(checklist.rows?.map(\.id), ["one"])
        XCTAssertNil(checklist.errorMessage)
        XCTAssertEqual(server.calls, ["GET \(path)", "POST \(path)", "PATCH \(path)/two", "PATCH \(path)/one", "DELETE \(path)/two"])
    }

    func testLoadFailureIsNotAnEmptyListAndWritesUseLastConfirmedRows() async {
        let server = MockServer { _ in throw Respond.offline }
        let checklist = SubtaskChecklist(itemID: "parent", api: server.client)
        await checklist.load()
        XCTAssertNil(checklist.rows)
        XCTAssertNotNil(checklist.errorMessage)

        server.handler = { _ in Respond.json([Subtask]()) }
        await checklist.load()
        XCTAssertEqual(checklist.rows, [])
        XCTAssertNil(checklist.errorMessage)

        let gate = Gate()
        server.handler = { _ in
            await gate.wait()
            return Respond.error(503, code: "unavailable", message: "Try again later")
        }
        await checklist.add(title: " \n ")
        let add = Task { await checklist.add(title: "Draft") }
        await gate.waitForRequest()
        await checklist.add(title: "Draft")
        XCTAssertTrue(checklist.isSaving)
        XCTAssertEqual(checklist.rows, [])
        await gate.open()
        let saved = await add.value
        XCTAssertFalse(saved)
        XCTAssertEqual(checklist.errorMessage, "Try again later")
        XCTAssertEqual(checklist.rows, [])
        await checklist.add(title: "Draft")
        XCTAssertEqual(server.calls.filter { $0.hasPrefix("POST ") }.count, 1)

        server.handler = { _ in throw Respond.offline }
        await checklist.load()
        XCTAssertTrue(checklist.requiresReload)
        let persisted = Subtask(id: "server-id", title: "Draft", completed: false)
        server.handler = { _ in Respond.json([persisted]) }
        await checklist.load()
        XCTAssertEqual(checklist.rows, [persisted])
        XCTAssertFalse(checklist.requiresReload)
        XCTAssertEqual(server.calls.filter { $0.hasPrefix("POST ") }.count, 1, "an ambiguous POST is never resent")
    }
}
