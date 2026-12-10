import Foundation
import XCTest
@testable import DaneTasksKit

@MainActor
final class ItemSearchTests: XCTestCase {
    func testNewQueryAndClearInvalidateInFlightResponses() async throws {
        let gate = Gate()
        let items = try Fixture.state().items
        let server = MockServer { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
            if query == "old" { await gate.wait() }
            return Respond.json(ItemSearchResponse(items: query == "old" ? items : Array(items.prefix(1))))
        }
        let search = ItemSearch(api: server.client)
        let old = Task { await search.search("old") }
        await gate.waitForRequest()
        await search.search(" new ")
        XCTAssertEqual(search.items, Array(items.prefix(1)))
        XCTAssertEqual(search.query, "new")
        await gate.open()
        await old.value
        XCTAssertEqual(search.items, Array(items.prefix(1)))

        let clearGate = Gate()
        server.handler = { _ in
            await clearGate.wait()
            return Respond.json(ItemSearchResponse(items: items))
        }
        let pending = Task { await search.search("pending") }
        await clearGate.waitForRequest()
        await search.search(" \n ")
        await clearGate.open()
        await pending.value
        XCTAssertTrue(search.items.isEmpty)
        XCTAssertFalse(search.isSearching)
        XCTAssertEqual(search.query, "")
        XCTAssertNil(search.errorMessage)
        XCTAssertEqual(server.requests.count, 3)
    }

    func testErrorsAreVisibleAndRetryRecoversWithoutMutatingFullState() async throws {
        let state = try Fixture.state()
        let server = MockServer { _ in Respond.error(503, code: "internal", message: "Try again") }
        let store = TaskStore(api: server.client, cache: nil, initialState: state)
        let search = ItemSearch(api: store.api)
        await search.search("milk")
        XCTAssertEqual(search.errorMessage, "Try again")
        XCTAssertFalse(search.isSearching)
        server.handler = { _ in Respond.json(ItemSearchResponse(items: Array(state.items.prefix(1)))) }
        await search.search("milk")
        XCTAssertNil(search.errorMessage)
        XCTAssertEqual(search.items.count, 1)
        XCTAssertEqual(store.state, state)
        XCTAssertNil(store.badgeCount)
    }

    func testCancelledSearchCannotPublishLateResults() async throws {
        let gate = Gate()
        let state = try Fixture.state()
        let server = MockServer { _ in
            await gate.wait()
            return Respond.json(ItemSearchResponse(items: state.items))
        }
        let search = ItemSearch(api: server.client)
        let pending = Task { await search.search("milk") }
        await gate.waitForRequest()
        pending.cancel()
        await gate.open()
        await pending.value
        XCTAssertTrue(search.items.isEmpty)
        XCTAssertNil(search.errorMessage)
        XCTAssertFalse(search.isSearching)
    }
}
