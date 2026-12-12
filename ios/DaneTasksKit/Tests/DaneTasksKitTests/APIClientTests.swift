import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DaneTasksKit

final class APIClientTests: XCTestCase {
    func testSearchTrimsAndEncodesLiteralQueryAndPreservesFullResults() async throws {
        let state = try Fixture.state()
        let items = Array(state.items.reversed())
        let server = MockServer { _ in Respond.json(ItemSearchResponse(items: items)) }
        let query = "Milk+Tea & 100%_ \"notes\"\\é?"

        let response = try await server.client.searchItems(query: " \n\(query)\n ")

        XCTAssertEqual(response.items, items)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(MockServer.describe(request), "GET /api/items")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertNil(request.httpBody)
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "q", value: query)])
        XCTAssertTrue(url.absoluteString.contains("%2B"))
        XCTAssertFalse(url.absoluteString.contains("+"))
    }

    func testSearchUsesStandardErrorsInsteadOfEmptyResults() async throws {
        let server = MockServer { _ in
            Respond.error(401, code: "unauthorized", message: "Invalid token")
        }
        do {
            _ = try await server.client.searchItems(query: "milk")
            XCTFail("expected unauthorized")
        } catch let error as APIError {
            XCTAssertEqual(error, .server(status: 401, code: "unauthorized", message: "Invalid token"))
        }
        server.handler = { _ in Respond.json(ItemSearchResponse(items: [])) }
        let response = try await server.client.searchItems(query: "missing")
        XCTAssertTrue(response.items.isEmpty)
    }

    func testFetchStateSendsBearerTokenAndDecodes() async throws {
        let server = MockServer { _ in (200, try Fixture.data("state")) }

        let state = try await server.client.fetchState()

        XCTAssertEqual(state.items.count, 3)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(MockServer.describe(request), "GET /api/state")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertNil(request.httpBody)
    }

    func testIncludeCompletedSinceQuery() async throws {
        let server = MockServer { _ in (200, try Fixture.data("state")) }

        _ = try await server.client.fetchState(includeCompletedSince: date("2026-12-08T20:00:00Z"))

        let url = try XCTUnwrap(server.requests.first?.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query, [URLQueryItem(name: "include_completed_since", value: "2026-12-08T20:00:00Z")])
    }

    func testBaseURLWithPathPrefix() async throws {
        let server = MockServer { _ in Respond.noContent }
        let client = APIClient(transport: StubTransport { request in
            XCTAssertEqual(request.url?.absoluteString, "https://nas.example.test/tasks/api/items/ABC")
            return try await server.handler(request)
        }, configuration: {
            ServerConfiguration(baseURL: URL(string: "https://nas.example.test/tasks")!, token: "t")
        })

        try await client.deleteItem(id: "ABC")
    }

    func testCaptureRequest() async throws {
        let server = MockServer { _ in (201, try Fixture.data("capture_response_warning")) }

        let response = try await server.client.capture(
            CaptureRequest(text: "buy milk", timezone: "America/Los_Angeles", source: "ios"))

        XCTAssertEqual(response.warning, "LLM request timed out; saved to Inbox as-is")
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(MockServer.describe(request), "POST /api/capture")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(try bodyObject(request), [
            "text": "buy milk", "timezone": "America/Los_Angeles", "source": "ios",
        ])
    }

    func testCapturePreviewAndReviewedItemsUseSeparateRequests() async throws {
        let previewItem = CapturePreviewItem(
            listID: "L1",
            sectionID: "S1",
            title: "Review plan",
            notes: "",
            dueAt: date("2026-12-13T17:00:00Z"),
            remindAt: nil,
            recurrence: nil,
            priority: 2
        )
        let created = try XCTUnwrap(Fixture.state().item(id: Fixture.milkID))
        let server = MockServer { request in
            if request.url?.path == "/api/capture/preview" {
                return Respond.json(CapturePreviewResponse(items: [previewItem], warning: nil))
            }
            return (201, try APIJSON.makeEncoder().encode(CaptureResponse(items: [created])))
        }
        let captureRequest = CaptureRequest(
            text: "Review plan tomorrow",
            timezone: "America/Los_Angeles",
            source: "ios"
        )

        let preview = try await server.client.previewCapture(captureRequest)
        XCTAssertEqual(preview.items, [previewItem])
        _ = try await server.client.capture(
            CaptureRequest(
                text: captureRequest.text,
                timezone: captureRequest.timezone,
                source: captureRequest.source,
                previewItems: preview.items
            )
        )

        XCTAssertEqual(server.calls, ["POST /api/capture/preview", "POST /api/capture"])
        let body = try bodyObject(server.requests[1])
        let reviewedItems = try XCTUnwrap(body["preview_items"] as? [[String: Any]])
        XCTAssertEqual(reviewedItems.count, 1)
        XCTAssertEqual(reviewedItems[0]["title"] as? String, "Review plan")
        XCTAssertEqual(reviewedItems[0]["list_id"] as? String, "L1")
        XCTAssertEqual(reviewedItems[0]["section_id"] as? String, "S1")
        XCTAssertEqual(reviewedItems[0]["due_at"] as? String, "2026-12-13T17:00:00Z")
    }

    func testCompleteAndSnoozePaths() async throws {
        let item = try XCTUnwrap(Fixture.state().item(id: Fixture.dentistID))
        let server = MockServer { _ in Respond.json(item) }

        _ = try await server.client.completeItem(id: item.id)
        _ = try await server.client.snoozeItem(id: item.id, .oneHour)

        XCTAssertEqual(server.calls, [
            "POST /api/items/\(item.id)/complete",
            "POST /api/items/\(item.id)/snooze",
        ])
        XCTAssertNil(server.requests[0].httpBody)
        XCTAssertEqual(try bodyObject(server.requests[1]), ["minutes": 60])
    }

    func testDeviceRegistrationAndTestPush() async throws {
        let server = MockServer { request in
            request.url?.path == "/api/devices/test-push" ? (200, try Fixture.data("test_push")) : Respond.noContent
        }

        try await server.client.registerDevice(DeviceRegistration(token: "abcd", environment: .production))
        let result = try await server.client.sendTestPush()

        XCTAssertEqual(server.calls, ["POST /api/devices", "POST /api/devices/test-push"])
        XCTAssertEqual(try bodyObject(server.requests[0]), ["token": "abcd", "environment": "production"])
        XCTAssertEqual(result, TestPushResult(sent: 1, failed: 0, removed: 0))
    }

    func testTestPushWhenAPNsDisabled() async throws {
        let server = MockServer { _ in (503, try Fixture.data("error_apns_disabled")) }

        do {
            _ = try await server.client.sendTestPush()
            XCTFail("expected an error")
        } catch let error as APIError {
            XCTAssertEqual(error, .server(status: 503, code: "apns_disabled", message: "APNs is not configured"))
            XCTAssertEqual(error.code, "apns_disabled")
            XCTAssertFalse(error.isPermanent)
        }
    }

    func testErrorClassification() async throws {
        let server = MockServer { _ in (404, try Fixture.data("error")) }

        do {
            _ = try await server.client.completeItem(id: "gone")
            XCTFail("expected an error")
        } catch let error as APIError {
            XCTAssertEqual(error, .server(status: 404, code: "not_found", message: "Item not found"))
            XCTAssertTrue(error.isPermanent)
        }

        XCTAssertTrue(APIError.server(status: 400, code: nil, message: nil).isPermanent)
        XCTAssertTrue(APIError.invalidResponse("bad json").isPermanent)
        for status in [401, 403, 408, 429, 500, 502, 503] {
            XCTAssertFalse(APIError.server(status: status, code: nil, message: nil).isPermanent, "\(status)")
        }
        XCTAssertFalse(APIError.transport("offline").isPermanent)
        XCTAssertFalse(APIError.notConfigured.isPermanent)
    }

    func testTransportErrorsBecomeTransportFailures() async throws {
        let server = MockServer { _ in throw Respond.offline }

        do {
            _ = try await server.client.fetchState()
            XCTFail("expected an error")
        } catch let error as APIError {
            guard case .transport = error else { return XCTFail("got \(error)") }
        }
    }

    func testNotConfigured() async throws {
        let client = APIClient(transport: StubTransport { _ in (200, Data()) }, configuration: { nil })

        do {
            _ = try await client.fetchState()
            XCTFail("expected an error")
        } catch let error as APIError {
            XCTAssertEqual(error, .notConfigured)
        }
    }

    func testNormalizesServerURL() {
        XCTAssertEqual(ServerConfiguration.normalizedBaseURL(from: " tasks.example.com/ ")?.absoluteString,
                       "https://tasks.example.com")
        XCTAssertEqual(ServerConfiguration.normalizedBaseURL(from: "http://nas.local:8080")?.absoluteString,
                       "http://nas.local:8080")
        XCTAssertNil(ServerConfiguration.normalizedBaseURL(from: ""))
        XCTAssertNil(ServerConfiguration.normalizedBaseURL(from: "ftp://example.com"))
        XCTAssertNil(ServerConfiguration.normalizedBaseURL(from: "https://example.com?x=1"))
    }
}
