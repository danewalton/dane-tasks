import XCTest

@MainActor
final class OrganizationDragTests: XCTestCase {
    private let app = XCUIApplication()
    private let fixturePort = ProcessInfo.processInfo.environment["FIXTURE_PORT"] ?? "18092"

    override func setUp() async throws {
        continueAfterFailure = false
        _ = try await server(
            "/reset",
            method: "POST",
            body: name.contains("Titles") ? ["demo": true, "long": true, "detailLong": true] : nil
        )
        // The layout is a saved setting, so each test says which one it starts in. The toggle test
        // changes it itself, which a launch argument would hide.
        var arguments = ["-serverURL", "http://127.0.0.1:\(fixturePort)"]
        if !name.contains("Toggle") { arguments += ["-listsLayout", name.contains("Blocks") ? "blocks" : "list"] }
        app.launchArguments = arguments
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let token = app.secureTextFields.firstMatch
        XCTAssertTrue(token.waitForExistence(timeout: 5))
        token.tap()
        token.typeText("ios-drag-test\n")
        app.buttons["Save"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deny = springboard.buttons["Don’t Allow"]
        if deny.waitForExistence(timeout: 2) { deny.tap() }
        app.tabBars.buttons["Lists"].tap()
        if !cell("groceries").exists { cell("home").tap() }
        app.tabBars.buttons["Inbox"].tap()
        let firstInboxTask = name.contains("Titles") ? "Call the dentist" : "Alpha"
        XCTAssertTrue(text(firstInboxTask).waitForExistence(timeout: 5))
    }

    override func tearDown() {
        if (testRun?.failureCount ?? 0) > 0 {
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        app.terminate()
    }

    func testWidgetLinksOpenMatchingTabs() throws {
        app.open(try XCTUnwrap(URL(string: "danetasks://today")))
        XCTAssertTrue(app.navigationBars["Today"].waitForExistence(timeout: 5))
        app.open(try XCTUnwrap(URL(string: "danetasks://inbox")))
        XCTAssertTrue(app.navigationBars["Inbox"].waitForExistence(timeout: 5))
        app.open(try XCTUnwrap(URL(string: "danetasks://capture")))
        XCTAssertTrue(app.navigationBars["Quick Capture"].waitForExistence(timeout: 5))
        app.terminate()
        app.open(try XCTUnwrap(URL(string: "danetasks://today")))
        XCTAssertTrue(app.navigationBars["Today"].waitForExistence(timeout: 5))
    }

    func testTitlesStayPinnedWhenContentIsPulledAndScrolled() {
        assertTitleStaysPinned("Inbox")
        assertListExtendsBehindTabBar()
        app.tabBars.buttons["Today"].tap()
        assertTitleStaysPinned("Today")
        app.tabBars.buttons["Lists"].tap()
        assertTitleStaysPinned("Lists")
        assertListExtendsBehindTabBar()

        cell("work").tap()
        assertTitleStaysPinned("Work")
        assertListExtendsBehindTabBar()
    }

    func testInboxDropPersistsAndSurvivesRefresh() async throws {
        let source = text("Alpha").coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        let destination = text("Charlie").coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 2.5))
        source.press(forDuration: 0.7, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 0.5)
        try await assertOrder(["bravo", "charlie", "alpha"])
        XCTAssertGreaterThan(text("Alpha").frame.minY, text("Charlie").frame.minY)
        try await refresh()
        XCTAssertGreaterThan(text("Alpha").frame.minY, text("Charlie").frame.minY)
        let saved = try await record("alpha", in: "items")
        XCTAssertEqual(saved["notes"] as? String, "Keep these notes")
        XCTAssertTrue(saved["due_at"] is NSNull)
        XCTAssertTrue(saved["remind_at"] is NSNull)
    }

    func testBulkInboxMoveSavesEachSelectedTask() async throws {
        app.buttons["More"].tap()
        app.buttons["Select Tasks"].tap()
        app.buttons["Alpha"].tap()
        app.buttons["Bravo"].tap()
        app.buttons["Move 2"].tap()
        app.buttons["Work"].tap()

        let alpha = try await record("alpha", in: "items") { $0["list_id"] as? String == "work" }
        let bravo = try await record("bravo", in: "items") { $0["list_id"] as? String == "work" }
        XCTAssertEqual(alpha["list_id"] as? String, "work")
        XCTAssertEqual(bravo["list_id"] as? String, "work")
        XCTAssertTrue(alpha["section_id"] is NSNull)
        XCTAssertTrue(bravo["section_id"] is NSNull)
    }

    func testSearchResultOpensTheTaskEditor() throws {
        app.tabBars.buttons["Search"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        search.typeText("Alpha")
        let result = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Alpha")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.tap()

        XCTAssertTrue(app.navigationBars["Details"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.textFields["Title"].exists || app.textViews["Title"].exists)
    }

    func testCapturePreviewCanClearParsedDateBeforeSaving() async throws {
        app.buttons["Quick Capture"].tap()
        app.typeText("Review plan tomorrow at 9am")
        app.buttons["Preview before adding"].tap()
        app.swipeUp()

        let dueDate = app.switches["Due date"]
        XCTAssertTrue(dueDate.waitForExistence(timeout: 5))
        dueDate.tap()
        let beforeSave = try await server("/inspect")
        XCTAssertEqual((beforeSave["items"] as? [[String: Any]])?.count, 6)
        app.buttons["Save"].tap()

        let saved = try await record("captured-6", in: "items")
        XCTAssertEqual(saved["title"] as? String, "Reviewed task")
        XCTAssertTrue(saved["due_at"] is NSNull)
        XCTAssertEqual(saved["list_id"] as? String, "work")
    }

    func testCancellationClearsPreviewWithoutSavingAndNextDragWorks() async throws {
        let end = app.navigationBars["Inbox"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        cell("charlie").coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
            .press(forDuration: 0.7, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertFalse(app.cells["organization-gap"].exists)
        let state = try await server("/inspect")
        XCTAssertEqual((state["patches"] as? [Any])?.count, 0)
        try await assertOrder(["alpha", "bravo", "charlie"])
        drag("alpha", onto: "charlie", y: 0.95)
        try await assertOrder(["bravo", "charlie", "alpha"])
    }

    func testQuickReleaseSavesWithoutWaitingForHover() async throws {
        cell("alpha").coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
            .press(
                forDuration: 0.5,
                thenDragTo: cell("charlie").coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.95)),
                withVelocity: .fast,
                thenHoldForDuration: 0
            )
        try await assertOrder(["bravo", "charlie", "alpha"])
        XCTAssertFalse(app.cells["organization-gap"].exists)
    }

    func testListsMoveIntoCollapsedFolderAndBackOut() async throws {
        app.tabBars.buttons["Lists"].tap()
        cell("home").tap()
        XCTAssertFalse(cell("groceries").exists)
        drag("errands", onto: "home")
        let nested = try await record("errands", in: "lists") { $0["folder_id"] as? String == "home" }
        XCTAssertEqual(nested["folder_id"] as? String, "home")
        cell("home").tap()
        XCTAssertTrue(cell("errands").waitForExistence(timeout: 3))
        drag("errands", onto: "work", x: 0.1, y: 0.95)
        let standalone = try await record("errands", in: "lists") { $0["folder_id"] is NSNull }
        XCTAssertTrue(standalone["folder_id"] is NSNull)
        XCTAssertLessThan(app.buttons["smart-tile-inbox"].frame.minY, cell("home").frame.minY)
        XCTAssertGreaterThan(cell("errands").frame.minY, cell("work").frame.minY)
    }

    func testFolderMovesWithItsListsAndInboxStaysPinned() async throws {
        app.tabBars.buttons["Lists"].tap()
        drag("home", onto: "work", y: 0.95)
        XCTAssertGreaterThan(cell("home").frame.minY, cell("work").frame.minY)
        XCTAssertGreaterThan(cell("groceries").frame.minY, cell("home").frame.minY)
        let list = try await record("groceries", in: "lists")
        XCTAssertEqual(list["folder_id"] as? String, "home")
        var folderRank = 0, workRank = 0
        for _ in 0..<50 {
            let saved = try await server("/inspect")
            folderRank = try XCTUnwrap((saved["folders"] as? [[String: Any]])?.first?["sort_order"] as? Int)
            workRank = try XCTUnwrap((saved["lists"] as? [[String: Any]])?.first { $0["id"] as? String == "work" }?["sort_order"] as? Int)
            if folderRank > workRank { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(folderRank, workRank)
        let state = try await server("/inspect")
        XCTAssertEqual((state["items"] as? [Any])?.count, 6)
        XCTAssertLessThan(app.buttons["smart-tile-inbox"].frame.minY, cell("errands").frame.minY)
    }

    func testTaskMovesIntoEmptyCollapsedSectionAndBackOut() async throws {
        openGroceries()
        drag("bread", onto: "dairy")
        var saved = try await record("bread", in: "items") { $0["section_id"] as? String == "dairy" }
        XCTAssertEqual(saved["section_id"] as? String, "dairy")
        cell("produce").tap()
        drag("bread", onto: "produce")
        saved = try await record("bread", in: "items") { $0["section_id"] as? String == "produce" }
        XCTAssertEqual(saved["section_id"] as? String, "produce")
        cell("produce").tap()
        drag("bread", onto: "cheese", x: 0.04, y: 0.95)
        saved = try await record("bread", in: "items") { $0["section_id"] is NSNull }
        XCTAssertTrue(saved["section_id"] is NSNull, "\(saved)")
        XCTAssertEqual(saved["list_id"] as? String, "groceries")
        XCTAssertLessThan(cell("bread").frame.minY, cell("dairy").frame.minY)
    }

    func testTaskDropsOntoOtherListName() async throws {
        openGroceries()
        cell("dairy").tap()
        cell("other-lists").tap()
        XCTAssertTrue(cell("work").waitForExistence(timeout: 3))
        drag("bread", onto: "work")
        let saved = try await record("bread", in: "items") { $0["list_id"] as? String == "work" }
        XCTAssertEqual(saved["list_id"] as? String, "work")
        XCTAssertTrue(saved["section_id"] is NSNull)
        XCTAssertFalse(cell("bread").exists)
    }

    func testFailedSaveKeepsTaskAndAllowsRetry() async throws {
        _ = try await server("/fail-next", method: "POST")
        drag("alpha", onto: "charlie", y: 0.95)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 3))
        app.alerts.buttons["OK"].tap()
        try await assertOrder(["alpha", "bravo", "charlie"])
        XCTAssertLessThan(cell("alpha").frame.minY, cell("bravo").frame.minY)
        XCTAssertFalse(app.cells["organization-gap"].exists)
        drag("alpha", onto: "charlie", y: 0.95)
        try await assertOrder(["bravo", "charlie", "alpha"])
    }

    func testBlocksLayoutMovesListIntoFolderAndBackOut() async throws {
        app.tabBars.buttons["Lists"].tap()
        XCTAssertTrue(cell("errands").waitForExistence(timeout: 3))
        drag("errands", onto: "home")
        let nested = try await record("errands", in: "lists") { $0["folder_id"] as? String == "home" }
        XCTAssertEqual(nested["folder_id"] as? String, "home")
        drag("errands", onto: "work", x: 0.1, y: 0.5)
        let standalone = try await record("errands", in: "lists") { $0["folder_id"] is NSNull }
        XCTAssertTrue(standalone["folder_id"] is NSNull)
        XCTAssertLessThan(cell("errands").frame.minY, cell("work").frame.minY + 1)
    }

    func testBlocksLayoutCancellationSavesNothing() async throws {
        app.tabBars.buttons["Lists"].tap()
        XCTAssertTrue(cell("errands").waitForExistence(timeout: 3))
        let end = app.navigationBars["Lists"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        cell("errands").coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
            .press(forDuration: 0.7, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertFalse(app.cells["organization-gap"].exists)
        XCTAssertTrue(cell("errands").exists)
        let state = try await server("/inspect")
        XCTAssertEqual((state["patches"] as? [Any])?.count, 0)
    }

    func testToggleLayoutBetweenListAndBlocks() async throws {
        app.tabBars.buttons["Lists"].tap()
        let width = app.collectionViews["organization-list"].frame.width
        app.buttons["View Options"].tap()
        app.buttons["Blocks"].tap()
        XCTAssertTrue(cell("work").waitForExistence(timeout: 3))
        XCTAssertLessThan(cell("work").frame.width, width * 0.6)
        app.buttons["View Options"].tap()
        app.buttons["List"].tap()
        XCTAssertGreaterThan(cell("work").frame.width, width * 0.8)
    }

    func testEdgeScrollReachesOffscreenRows() async throws {
        _ = try await server("/reset", method: "POST", body: ["long": true])
        try await refresh()
        XCTAssertTrue(text("Task 0").waitForExistence(timeout: 3))
        let tabBar = app.tabBars.firstMatch
        let end = tabBar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -20))
        cell("alpha").coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
            .press(forDuration: 0.7, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 3)
        let state = try await server("/inspect")
        let items = try XCTUnwrap(state["items"] as? [[String: Any]])
        let order = items.filter { $0["list_id"] as? String == "inbox" }
            .sorted { ($0["sort_order"] as? Int ?? 0) < ($1["sort_order"] as? Int ?? 0) }
            .compactMap { $0["id"] as? String }
        XCTAssertGreaterThan(try XCTUnwrap(order.firstIndex(of: "alpha")), 10)
        XCTAssertFalse(app.cells["organization-gap"].exists)
    }

    func testActionsMenuStillReordersWithoutDragging() async throws {
        app.buttons["Actions for Alpha"].tap()
        app.buttons["Move Down"].tap()
        try await assertOrder(["bravo", "alpha", "charlie"])
    }

    func testInboxActionsOpenFullDetailsAndPersistSubtasksIndependentlyOfTaskSave() {
        func openDetails() {
            app.buttons["Actions for Alpha"].tap()
            app.buttons["Edit Details"].tap()
            XCTAssertTrue(app.navigationBars["Details"].waitForExistence(timeout: 3))
        }
        func reveal(_ element: XCUIElement) {
            for _ in 0..<5 where !element.isHittable { app.swipeUp() }
            XCTAssertTrue(element.isHittable)
        }

        openDetails()
        let field = app.textFields["New subtask"]
        reveal(field)
        field.tap()
        field.typeText("Book venue\n")
        let subtask = app.buttons["Book venue"]
        XCTAssertTrue(subtask.waitForExistence(timeout: 3))
        subtask.tap()
        let checked = NSPredicate(format: "value == %@", "Completed")
        let updated = XCTNSPredicateExpectation(predicate: checked, object: subtask)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 3), .completed)
        app.navigationBars.buttons["Cancel"].tap()
        openDetails()
        reveal(subtask)
        XCTAssertEqual(subtask.value as? String, "Completed")
    }

    func testTriageTapsAndNativeSwipesStillWorkFromListsTab() async throws {
        openInboxFromLists()
        text("Alpha").tap()
        XCTAssertTrue(app.navigationBars["Edit Title"].waitForExistence(timeout: 3))
        app.buttons["Cancel"].tap()
        cell("alpha").coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.7)).tap()
        XCTAssertTrue(app.navigationBars["Move To"].waitForExistence(timeout: 3))
        app.buttons["Cancel"].tap()
        let unchanged = try await server("/inspect")
        XCTAssertEqual((unchanged["patches"] as? [Any])?.count, 0)
        cell("charlie").swipeRight()
        if app.buttons["Done"].exists { app.buttons["Done"].tap() }
        let completed = try await record("charlie", in: "items") { $0["completed_at"] is String }
        XCTAssertNotNil(completed["completed_at"] as? String)
        cell("bravo").swipeLeft()
        app.buttons["Delete"].tap()
        let state = try await server("/inspect")
        XCTAssertFalse(try XCTUnwrap(state["items"] as? [[String: Any]]).contains { $0["id"] as? String == "bravo" })
    }

    func testComposerAddsSeveralTasksAndReplacesPlusButton() async throws {
        XCTAssertTrue(app.buttons["Quick Capture"].exists)
        app.buttons["More"].tap()
        app.buttons["Add Item"].tap()
        let field = app.textFields["New Task"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Quick Capture"].exists)
        field.typeText("Walk the dog\n")
        XCTAssertTrue(text("Walk the dog").waitForExistence(timeout: 3))
        field.typeText("Buy stamps\n")
        XCTAssertTrue(text("Buy stamps").waitForExistence(timeout: 3))
        var titles: [String] = []
        for _ in 0..<30 {
            let state = try await server("/inspect")
            let items = try XCTUnwrap(state["items"] as? [[String: Any]])
            titles = items.filter { $0["list_id"] as? String == "inbox" }.compactMap { $0["title"] as? String }
            if titles.contains("Walk the dog"), titles.contains("Buy stamps") { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(titles.contains("Walk the dog") && titles.contains("Buy stamps"), "\(titles)")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Quick Capture"].waitForExistence(timeout: 3))
        XCTAssertFalse(field.exists)
    }

    private func cell(_ id: String) -> XCUIElement {
        app.cells["organization-row-\(id)"]
    }

    private func assertListExtendsBehindTabBar(file: StaticString = #filePath, line: UInt = #line) {
        let list = app.collectionViews["organization-list"]
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertTrue(tabBar.exists, file: file, line: line)
        XCTAssertGreaterThanOrEqual(list.frame.maxY, tabBar.frame.maxY - 1, file: file, line: line)
    }

    private func assertTitleStaysPinned(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let navigationBar = app.navigationBars[title]
        XCTAssertTrue(navigationBar.waitForExistence(timeout: 5), file: file, line: line)

        func assertTitleIsInsideNavigationBar() {
            let titleLabel = navigationBar.staticTexts[title].firstMatch
            XCTAssertTrue(titleLabel.exists, file: file, line: line)
            XCTAssertLessThanOrEqual(navigationBar.frame.height, 64, file: file, line: line)
            XCTAssertGreaterThanOrEqual(titleLabel.frame.minY, navigationBar.frame.minY - 2, file: file, line: line)
            XCTAssertLessThanOrEqual(titleLabel.frame.maxY, navigationBar.frame.maxY + 2, file: file, line: line)
        }

        assertTitleIsInsideNavigationBar()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            .press(
                forDuration: 0.01,
                thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
                withVelocity: .slow,
                thenHoldForDuration: 1
            )
        assertTitleIsInsideNavigationBar()

        app.swipeUp()
        assertTitleIsInsideNavigationBar()
        app.swipeDown()
        assertTitleIsInsideNavigationBar()
    }

    private func refresh() async throws {
        let beforeState = try await server("/inspect")
        let before = try XCTUnwrap(beforeState["reads"] as? Int)
        let list = app.collectionViews["organization-list"]
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            .press(forDuration: 0.01, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        for _ in 0..<30 {
            let state = try await server("/inspect")
            if try XCTUnwrap(state["reads"] as? Int) > before { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Pull to refresh did not fetch state")
    }

    private func drag(_ source: String, onto destination: String, x: CGFloat = 0.4, y: CGFloat = 0.5) {
        cell(source).coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
            .press(
                forDuration: 0.7,
                thenDragTo: cell(destination).coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)),
                withVelocity: .slow,
                thenHoldForDuration: 0.5
            )
    }

    private func openGroceries() {
        app.tabBars.buttons["Lists"].tap()
        cell("groceries").tap()
        XCTAssertTrue(cell("bread").waitForExistence(timeout: 3))
        if !cell("milk").exists { cell("dairy").tap() }
        if cell("produce").buttons.firstMatch.value as? String == "Collapsed" { cell("produce").tap() }
    }

    /// Drops show at once and save in the background, so wait for the saved record to match.
    private func record(
        _ id: String,
        in key: String,
        until matches: ([String: Any]) -> Bool = { _ in true }
    ) async throws -> [String: Any] {
        var found: [String: Any] = [:]
        for _ in 0..<50 {
            let state = try await server("/inspect")
            let records = try XCTUnwrap(state[key] as? [[String: Any]])
            found = try XCTUnwrap(records.first { $0["id"] as? String == id })
            if matches(found) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        return found
    }

    private func openInboxFromLists() {
        app.tabBars.buttons["Lists"].tap()
        app.buttons["smart-tile-inbox"].tap()
    }


    private func text(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: title).firstMatch
    }

    private func assertOrder(_ expected: [String]) async throws {
        var order: [String] = []
        for _ in 0..<30 {
            let state = try await server("/inspect")
            let items = try XCTUnwrap(state["items"] as? [[String: Any]])
            order = items.filter { $0["list_id"] as? String == "inbox" }
                .sorted { ($0["sort_order"] as? Int ?? 0) < ($1["sort_order"] as? Int ?? 0) }
                .compactMap { $0["id"] as? String }
            if order == expected { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(order, expected)
    }

    private func server(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixturePort)" + path))
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
