import Foundation
import XCTest
@testable import DaneTasksKit

/// Decoding and encoding against the shapes in docs/architecture.md.
final class ModelCodingTests: XCTestCase {
    func testDecodesStateSnapshot() throws {
        let state = try Fixture.state()

        XCTAssertEqual(state.serverTime, date("2026-12-09T20:00:00Z"))
        XCTAssertEqual(state.lists.map(\.name), ["Inbox", "Groceries"])
        XCTAssertNil(state.lists[0].color)
        XCTAssertNil(state.lists[0].icon)
        XCTAssertEqual(state.lists[1].icon, "cart")
        XCTAssertEqual(state.sections.map(\.name), ["Dairy", "Produce"])
        XCTAssertEqual(state.sections[0].listID, Fixture.groceriesID)

        let dentist = try XCTUnwrap(state.item(id: Fixture.dentistID))
        XCTAssertNil(dentist.sectionID)
        XCTAssertEqual(dentist.rawInput, "remind me thu 2pm to call dentist")
        XCTAssertEqual(dentist.dueAt, date("2026-12-10T22:00:00Z"))
        XCTAssertEqual(dentist.remindAt, date("2026-12-10T22:00:00Z"))
        XCTAssertEqual(dentist.priority, 2)
        XCTAssertNil(dentist.completedAt)
        XCTAssertNil(dentist.notifiedAt)

        let milk = try XCTUnwrap(state.item(id: Fixture.milkID))
        XCTAssertEqual(milk.sectionID, Fixture.dairyID)
        XCTAssertEqual(milk.notes, "2% if they have it")
        XCTAssertNil(milk.rawInput)
        XCTAssertNil(milk.dueAt)

        let coffee = try XCTUnwrap(state.item(id: Fixture.coffeeID))
        XCTAssertTrue(coffee.isCompleted)
        XCTAssertEqual(coffee.notifiedAt, date("2026-12-09T17:00:05Z"))
    }

    func testStateEncodesBackToTheSameJSON() throws {
        // Nullable fields must come out as `null`, not be left out.
        let fixture = try Fixture.data("state")
        let state = try APIJSON.makeDecoder().decode(AppState.self, from: fixture)
        let encoded = try APIJSON.makeEncoder().encode(state)

        XCTAssertEqual(try jsonObject(encoded), try jsonObject(fixture))
    }

    func testItemWithMissingDefaultedFieldsStillDecodes() throws {
        let json = """
        {"id":"A","list_id":"L","title":"Bare","created_at":"2026-12-09T20:00:00Z","updated_at":"2026-12-09T20:00:00Z"}
        """
        let item = try APIJSON.makeDecoder().decode(TaskItem.self, from: Data(json.utf8))
        XCTAssertEqual(item.notes, "")
        XCTAssertEqual(item.priority, 0)
        XCTAssertEqual(item.sortOrder, 0)
        XCTAssertNil(item.sectionID)
        XCTAssertNil(item.recurrence)
    }

    func testCaptureResponseWithoutWarning() throws {
        let response = try Fixture.decode(CaptureResponse.self, "capture_response")
        XCTAssertNil(response.warning)
        XCTAssertEqual(response.items.map(\.title), ["Eggs", "Call dentist"])
        XCTAssertEqual(response.items[0].sectionID, Fixture.dairyID)
        XCTAssertEqual(response.items[1].remindAt, date("2026-12-10T22:00:00Z"))

        // The field stays absent when re-encoded, matching the server.
        let encoded = try jsonObject(APIJSON.makeEncoder().encode(response))
        XCTAssertNil(encoded["warning"])
    }

    func testCaptureResponseWithWarning() throws {
        let response = try Fixture.decode(CaptureResponse.self, "capture_response_warning")
        XCTAssertEqual(response.warning, "LLM request timed out; saved to Inbox as-is")
        XCTAssertEqual(response.items.count, 1)
        XCTAssertEqual(response.items[0].listID, Fixture.inboxID)
    }

    func testErrorBody() throws {
        let body = try Fixture.decode(APIErrorBody.self, "error")
        XCTAssertEqual(body.error.code, "not_found")
        XCTAssertEqual(body.error.message, "Item not found")
    }

    func testTestPushResult() throws {
        let result = try Fixture.decode(TestPushResult.self, "test_push")
        XCTAssertEqual(result, TestPushResult(sent: 1, failed: 0, removed: 0))
    }

    func testCaptureRequestBody() throws {
        let request = CaptureRequest(text: "milk", timezone: "America/Los_Angeles", source: "ios")
        let body = try jsonObject(APIJSON.makeEncoder().encode(request))
        XCTAssertEqual(body, ["text": "milk", "timezone": "America/Los_Angeles", "source": "ios"])
    }

    func testReviewedCaptureItemUsesServerFieldNames() throws {
        let item = CapturePreviewItem(
            listID: "L1",
            sectionID: nil,
            title: "Milk",
            notes: "",
            dueAt: date("2026-12-13T17:00:00Z"),
            remindAt: nil,
            recurrence: .weekly,
            priority: 2
        )
        let request = CaptureRequest(
            text: "milk every week",
            timezone: "America/Los_Angeles",
            source: "ios",
            previewItems: [item]
        )

        let body = try jsonObject(APIJSON.makeEncoder().encode(request))
        let items = try XCTUnwrap(body["preview_items"] as? [[String: Any]])
        XCTAssertEqual(items[0]["list_id"] as? String, "L1")
        XCTAssertNil(items[0]["section_id"])
        XCTAssertEqual(items[0]["due_at"] as? String, "2026-12-13T17:00:00Z")
        XCTAssertEqual(items[0]["recurrence"] as? String, "weekly")
        XCTAssertEqual(items[0]["priority"] as? Int, 2)
    }

    func testSnoozeBodies() throws {
        let minutes = try jsonObject(APIJSON.makeEncoder().encode(SnoozeRequest.oneHour))
        XCTAssertEqual(minutes, ["minutes": 60])

        let until = try jsonObject(APIJSON.makeEncoder().encode(SnoozeRequest.until("2026-12-10T09:00:00-08:00")))
        XCTAssertEqual(until, ["until": "2026-12-10T09:00:00-08:00"])

        let decoded = try APIJSON.makeDecoder().decode(SnoozeRequest.self, from: Data(#"{"minutes":15}"#.utf8))
        XCTAssertEqual(decoded, .minutes(15))
    }

    func testItemUpdateSendsOnlyChangedFieldsAndNullForCleared() throws {
        let update = ItemUpdate(listID: "L2", sectionID: .clear, remindAt: .set(date("2026-12-10T17:00:00Z")))
        let body = try jsonObject(APIJSON.makeEncoder().encode(update))
        XCTAssertEqual(body, [
            "list_id": "L2",
            "section_id": NSNull(),
            "remind_at": "2026-12-10T17:00:00Z",
        ])
    }

    func testItemUpdateDiff() throws {
        let original = try XCTUnwrap(Fixture.state().item(id: Fixture.dentistID))
        XCTAssertNil(ItemUpdate(from: original, to: original))

        let changed = edited(original) {
            $0.title = "Call the dentist"
            $0.dueAt = nil
        }
        XCTAssertEqual(ItemUpdate(from: original, to: changed), ItemUpdate(title: "Call the dentist", dueAt: .clear))
    }

    func testRecurrenceCreationAndEditingKeepOmittedAndClearedDistinct() throws {
        let original = try XCTUnwrap(Fixture.state().item(id: Fixture.milkID))
        let recurring = edited(original) { $0.recurrence = .weekdays }
        let create = NewItem(listID: original.listID, title: original.title, recurrence: .weekdays)
        XCTAssertEqual(try jsonObject(APIJSON.makeEncoder().encode(create))["recurrence"] as? String, "weekdays")
        let set = try XCTUnwrap(ItemUpdate(from: original, to: recurring))
        XCTAssertEqual(try jsonObject(APIJSON.makeEncoder().encode(set)), ["recurrence": "weekdays"])
        XCTAssertEqual(set.applied(to: original, now: original.updatedAt), recurring)
        let clear = try XCTUnwrap(ItemUpdate(from: recurring, to: original))
        XCTAssertEqual(try jsonObject(APIJSON.makeEncoder().encode(clear)), ["recurrence": NSNull()])
        XCTAssertEqual(clear.applied(to: recurring, now: original.updatedAt), original)
        let titleOnly = try XCTUnwrap(ItemUpdate(from: recurring, to: edited(recurring) { $0.title = "Renamed" }))
        XCTAssertEqual(try jsonObject(APIJSON.makeEncoder().encode(titleOnly)), ["title": "Renamed"])
    }

    func testItemUpdateAppliedClearsNotifiedAtForNewReminder() throws {
        let notified = edited(try XCTUnwrap(Fixture.state().item(id: Fixture.dentistID))) {
            $0.notifiedAt = date("2026-12-10T22:00:01Z")
        }
        let later = date("2026-12-11T01:00:00Z")
        let result = ItemUpdate(remindAt: .set(later)).applied(to: notified, now: later)
        XCTAssertEqual(result.remindAt, later)
        XCTAssertNil(result.notifiedAt)
    }

    func testNewListOmitsUnsetFields() throws {
        let body = try jsonObject(APIJSON.makeEncoder().encode(NewList(name: "Work")))
        XCTAssertEqual(body, ["name": "Work"])
    }

    func testDeviceRegistrationBodyAndHexToken() throws {
        let token = DeviceToken.hexString(from: Data([0x00, 0x0f, 0xa0, 0xff]))
        XCTAssertEqual(token, "000fa0ff")

        let body = try jsonObject(APIJSON.makeEncoder().encode(DeviceRegistration(token: token, environment: .sandbox)))
        XCTAssertEqual(body, ["token": "000fa0ff", "environment": "sandbox"])
    }
}
