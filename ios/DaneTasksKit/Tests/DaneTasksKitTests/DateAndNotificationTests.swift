import Foundation
import XCTest
@testable import DaneTasksKit

final class RFC3339Tests: XCTestCase {
    func testParsesServerFormat() {
        XCTAssertEqual(RFC3339.parse("2026-12-09T20:00:00Z"), Date(timeIntervalSince1970: 1_796_846_400))
    }

    func testParsesOffsetsAndFractions() {
        let utc = RFC3339.parse("2026-12-10T17:00:00Z")
        XCTAssertEqual(RFC3339.parse("2026-12-10T09:00:00-08:00"), utc)
        XCTAssertEqual(RFC3339.parse("2026-12-11T02:00:00+09:00"), utc)
        XCTAssertEqual(RFC3339.parse("2026-12-10T17:00:00.250Z")?.timeIntervalSince1970,
                       utc.map { $0.timeIntervalSince1970 + 0.25 })
    }

    func testRejectsInvalidText() {
        for text in ["", "2026-12-10", "2026-12-10T17:00:00", "2026-02-30T00:00:00Z",
                     "2026-12-10T24:00:00Z", "2026-12-10T17:00:00+0800", "2026-12-10T17:00:00Zjunk"] {
            XCTAssertNil(RFC3339.parse(text), text)
        }
    }

    func testFormatsUTCAndOffsets() throws {
        let instant = try XCTUnwrap(RFC3339.parse("2026-12-10T17:00:00Z"))
        XCTAssertEqual(RFC3339.string(from: instant), "2026-12-10T17:00:00Z")

        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        XCTAssertEqual(RFC3339.string(from: instant, timeZone: losAngeles), "2026-12-10T09:00:00-08:00")

        let kolkata = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        XCTAssertEqual(RFC3339.string(from: instant, timeZone: kolkata), "2026-12-10T22:30:00+05:30")
    }

    func testRoundTripsAcrossManyDates() {
        // Every ~1.3 days from 1969 to 2100, including leap days and pre-1970 dates.
        var seconds = -86_400 * 400
        while seconds < 4_102_444_800 {
            let original = Date(timeIntervalSince1970: TimeInterval(seconds))
            XCTAssertEqual(RFC3339.parse(RFC3339.string(from: original)), original)
            seconds += 113_317
        }
    }
}

final class SnoozeDatesTests: XCTestCase {
    private func calendar(_ identifier: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: identifier))
        return calendar
    }

    private func tomorrow(_ now: String, in zone: String) throws -> SnoozeRequest {
        SnoozeDates.tomorrowMorningRequest(now: date(now), calendar: try calendar(zone))
    }

    func testMiddayGoesToNextMorning() throws {
        // 12:00 PST on Dec 9.
        XCTAssertEqual(try tomorrow("2026-12-09T20:00:00Z", in: "America/Los_Angeles"),
                       .until("2026-12-10T09:00:00-08:00"))
    }

    func testLateEveningUsesLocalDayNotUTCDay() throws {
        // 23:30 PST on Dec 9 is already Dec 10 in UTC.
        XCTAssertEqual(try tomorrow("2026-12-10T07:30:00Z", in: "America/Los_Angeles"),
                       .until("2026-12-10T09:00:00-08:00"))
    }

    func testJustAfterMidnightSkipsToTheFollowingDay() throws {
        // 00:30 PST on Dec 10.
        XCTAssertEqual(try tomorrow("2026-12-10T08:30:00Z", in: "America/Los_Angeles"),
                       .until("2026-12-11T09:00:00-08:00"))
    }

    func testDaylightSavingChanges() throws {
        // US clocks spring forward on Sun Mar 8, 2026 and fall back on Sun Nov 1, 2026.
        XCTAssertEqual(try tomorrow("2026-03-07T20:00:00Z", in: "America/Los_Angeles"),
                       .until("2026-03-08T09:00:00-07:00"))
        XCTAssertEqual(try tomorrow("2026-10-31T19:00:00Z", in: "America/Los_Angeles"),
                       .until("2026-11-01T09:00:00-08:00"))
    }

    func testEndOfYearAndOtherZones() throws {
        XCTAssertEqual(try tomorrow("2026-12-31T20:00:00Z", in: "America/Los_Angeles"),
                       .until("2027-01-01T09:00:00-08:00"))
        XCTAssertEqual(try tomorrow("2026-12-09T20:00:00Z", in: "Asia/Tokyo"),
                       .until("2026-12-11T09:00:00+09:00"))
        XCTAssertEqual(try tomorrow("2026-12-09T20:00:00Z", in: "UTC"),
                       .until("2026-12-10T09:00:00Z"))
    }

    func testSnoozeRemindAtForOptimisticUpdates() {
        let now = date("2026-12-09T20:00:00Z")
        XCTAssertEqual(SnoozeRequest.oneHour.remindAt(now: now), date("2026-12-09T21:00:00Z"))
        XCTAssertEqual(SnoozeRequest.until("2026-12-10T09:00:00-08:00").remindAt(now: now), date("2026-12-10T17:00:00Z"))
    }
}

final class ReminderNotificationTests: XCTestCase {
    func testDigestButtonsUseDisplayedIDsAndIgnoreInvalidPayloads() throws {
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Fixture.data("apns_digest_payload")) as? [String: Any])
        let aps = try XCTUnwrap(payload["aps"] as? [String: Any])
        let category = try XCTUnwrap(aps["category"] as? String)
        let ids = try XCTUnwrap(DigestNotification.itemIDs(category: category, userInfo: payload))
        XCTAssertEqual(DigestNotification.itemID(for: "DIGEST_DONE_2", in: ids), "01JF0B2C3D4E5F6G7H8J9K0M1P")
        XCTAssertNil(DigestNotification.itemID(for: "DIGEST_DONE_3", in: ids))
        XCTAssertNil(DigestNotification.itemIDs(category: "DAILY_DIGEST_1", userInfo: payload))
        XCTAssertNil(DigestNotification.itemIDs(category: category, userInfo: ["digest_item_ids": ["id", ""]]))
        XCTAssertEqual(DigestNotification.itemIDs(category: "DAILY_DIGEST_0", userInfo: ["digest_item_ids": []]), [])
    }

    func testReadsItemIDFromPayload() throws {
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Fixture.data("apns_payload")) as? [String: Any])
        var userInfo: [AnyHashable: Any] = [:]
        for (key, value) in payload { userInfo[key] = value }

        XCTAssertEqual(ReminderNotification.itemID(from: userInfo), Fixture.dentistID)
        let aps = try XCTUnwrap(payload["aps"] as? [String: Any])
        XCTAssertEqual(aps["category"] as? String, ReminderNotification.categoryIdentifier)
    }

    func testMissingOrInvalidItemID() {
        XCTAssertNil(ReminderNotification.itemID(from: [:]))
        XCTAssertNil(ReminderNotification.itemID(from: ["item_id": 42]))
        XCTAssertNil(ReminderNotification.itemID(from: ["item_id": ""]))
    }

    func testActionIdentifiersMatchContract() {
        XCTAssertEqual(ReminderAction.allCases.map(\.rawValue), ["COMPLETE", "SNOOZE_1H", "SNOOZE_TOMORROW"])
    }

    func testActionsMapToAPICalls() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let now = date("2026-12-09T20:00:00Z")

        XCTAssertEqual(ReminderAction.complete.mutation(itemID: "X", now: now, calendar: calendar),
                       .complete(itemID: "X"))
        XCTAssertEqual(ReminderAction.snoozeOneHour.mutation(itemID: "X", now: now, calendar: calendar),
                       .snooze(itemID: "X", request: .minutes(60)))
        XCTAssertEqual(ReminderAction.snoozeTomorrow.mutation(itemID: "X", now: now, calendar: calendar),
                       .snooze(itemID: "X", request: .until("2026-12-10T09:00:00-08:00")))
    }
}
