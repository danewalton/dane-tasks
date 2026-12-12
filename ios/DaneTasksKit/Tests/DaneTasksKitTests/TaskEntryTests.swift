import Foundation
import XCTest
@testable import DaneTasksKit

final class TaskEntryTests: XCTestCase {
    func testSharedLinkSurvivesEditsAndIsSavedOnlyOnce() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/article?q=one%20two#here"))
        var draft = try XCTUnwrap(ShareDraft(text: url.absoluteString, url: nil, suggestedTitle: "Page title"))
        XCTAssertEqual(draft.title, "Page title")
        draft.title = "  Read after lunch  "
        draft.notes = "From a friend"
        let item = try draft.item(in: "inbox")
        XCTAssertEqual(item.title, "Read after lunch")
        XCTAssertEqual(item.notes, "From a friend\n\n" + url.absoluteString)
        draft.notes = item.notes!
        XCTAssertEqual(try draft.item(in: "inbox").notes, item.notes)
        draft.title = "\n"
        XCTAssertThrowsError(try draft.item(in: "inbox"))
    }

    func testTextSharePreservesOriginalWhenAbbreviatedAndRejectsUnsupportedInput() throws {
        let text = String(repeating: "☕", count: 100) + "\nDetails: https://example.test"
        let draft = try XCTUnwrap(ShareDraft(text: text, url: nil))
        XCTAssertLessThan(draft.title.count, 100)
        XCTAssertEqual(try draft.item(in: "in").notes, text)
        let short = try XCTUnwrap(ShareDraft(text: "Buy milk", url: nil))
        XCTAssertEqual(short.title, "Buy milk")
        XCTAssertTrue(short.notes.isEmpty)
        XCTAssertNil(ShareDraft(text: " ", url: nil))
        XCTAssertNil(ShareDraft(text: "Private file", url: URL(fileURLWithPath: "/private/file")))
    }

    func testShareRejectsMissingOrOtherConnectionsInbox() throws {
        let id = UUID()
        let snapshot = WidgetSnapshot(state: try Fixture.state(), connectionID: id, syncedAt: Date())
        XCTAssertEqual(try snapshot.shareInbox(for: id), Fixture.inboxID)
        XCTAssertThrowsError(try snapshot.shareInbox(for: UUID()))
        // A pre-upgrade snapshot still serves widgets but cannot route a share.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        json.removeValue(forKey: "inboxID")
        let old = try JSONDecoder().decode(WidgetSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertThrowsError(try old.shareInbox(for: id))
    }

    func testShareAfterSwitchMakesNoRequestAndConfirmedSavePostsOneLiteralItem() async throws {
        let state = try Fixture.state()
        let connection = UUID()
        let snapshot = WidgetSnapshot(state: state, connectionID: connection, syncedAt: Date())
        let draft = try XCTUnwrap(ShareDraft(text: "Read later", url: URL(string: "https://example.test/one")))
        let server = MockServer { _ in Respond.json(state.items[0], status: 201) }
        do {
            try await draft.save(previewedConnection: UUID(), connection: connection, snapshot: snapshot, api: server.client)
            XCTFail("the preview belongs to a different connection")
        } catch TaskEntryError.changedConnection {}
        XCTAssertTrue(server.calls.isEmpty)
        try await draft.save(previewedConnection: connection, connection: connection, snapshot: snapshot, api: server.client)
        XCTAssertEqual(server.calls, ["POST /api/items"])
        let body = try bodyObject(XCTUnwrap(server.requests.first))
        XCTAssertEqual(body["list_id"] as? String, Fixture.inboxID)
        XCTAssertEqual(body["title"] as? String, "Read later")
        XCTAssertEqual(body["notes"] as? String, "https://example.test/one")
    }

    func testShortcutCaptureUsesParserAndPreservesFallbackWarning() async throws {
        let server = MockServer { _ in (200, try Fixture.data("capture_response_warning")) }
        let actions = ShortcutTasks(api: server.client, connectionID: UUID())
        let response = try await actions.add("  tea at 9  ", timeZone: TimeZone(identifier: "America/Los_Angeles")!)
        XCTAssertNotNil(response.warning)
        XCTAssertEqual(server.calls, ["POST /api/capture"])
        let body = try bodyObject(XCTUnwrap(server.requests.first))
        XCTAssertEqual(body["source"] as? String, "shortcut")
        XCTAssertEqual(body["text"] as? String, "tea at 9")
        XCTAssertEqual(body["timezone"] as? String, "America/Los_Angeles")
        do { _ = try await actions.add(" \n"); XCTFail("blank captures aren't sent") }
        catch TaskEntryError.emptyTitle {}
        XCTAssertEqual(server.calls.count, 1)
    }

    func testCompletionUsesChosenIDNotAmbiguousTitleAndRejectsOtherConnection() async throws {
        let fixture = try Fixture.state()
        let milk = try XCTUnwrap(fixture.item(id: Fixture.milkID))
        let other = edited(milk) { $0.id = "other"; $0.listID = Fixture.inboxID }
        let state = AppState(lists: fixture.lists, items: [
            milk, other, edited(milk) { $0.id = "done"; $0.completedAt = Date() },
            edited(milk) { $0.id = "local-placeholder" },
        ], serverTime: Date())
        let server = MockServer { request in
            request.httpMethod == "GET" ? Respond.json(state) : Respond.json(edited(other) { $0.completedAt = Date() })
        }
        let service = ShortcutTasks(api: server.client, connectionID: UUID())
        let choices = try await service.choices(matching: milk.title.uppercased())
        XCTAssertEqual(choices.count, 2)
        XCTAssertEqual(Set(choices.map(\.list)).count, 2)
        let selected = try XCTUnwrap(choices.first { $0.id.hasSuffix(":other") })
        do {
            _ = try await ShortcutTasks(api: server.client, connectionID: UUID()).complete(selection: selected.id)
            XCTFail("a saved shortcut cannot target the new connection")
        } catch TaskEntryError.changedConnection {}
        let completed = try await service.complete(selection: selected.id)
        XCTAssertEqual(completed.id, "other")
        XCTAssertEqual(server.calls, ["GET /api/state", "POST /api/items/other/complete"])
    }
}
