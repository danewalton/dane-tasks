import XCTest

/// Walks the main screens against the demo fixture and saves PNGs for visual review.
/// Set SCREENSHOT_DIR to choose where they go; SCREENSHOT_STYLE=dark and SCREENSHOT_TYPE=large change the look.
@MainActor
final class ScreenshotTests: XCTestCase {
    private let app = XCUIApplication()
    private let environment = ProcessInfo.processInfo.environment
    private var fixturePort: String { environment["FIXTURE_PORT"] ?? "18092" }
    private var originalAppearance: XCUIDevice.Appearance?
    private var screenshotDirectory: String? {
        environment["SCREENSHOT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    }

    override func setUp() async throws {
        try XCTSkipUnless(screenshotDirectory != nil, "Screenshots only run when SCREENSHOT_DIR is set")
        continueAfterFailure = true
        try await resetFixture()
        if let style = environment["SCREENSHOT_STYLE"] {
            originalAppearance = XCUIDevice.shared.appearance
            XCUIDevice.shared.appearance = style == "dark" ? .dark : .light
        }
        var arguments = ["-serverURL", "http://127.0.0.1:\(fixturePort)"]
        if environment["SCREENSHOT_TYPE"] == "large" {
            arguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        }
        if name.contains("DragHover") { arguments += ["-listsLayout", "list"] }
        if name.contains("BlocksFromLaunch") { arguments += ["-listsLayout", "blocks"] }
        app.launchArguments = arguments
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let token = app.secureTextFields.firstMatch
        XCTAssertTrue(token.waitForExistence(timeout: 5))
        token.tap()
        token.typeText("ios-drag-test\n")
        app.buttons["Save"].tap()
        let deny = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Don’t Allow"]
        if deny.waitForExistence(timeout: 2) { deny.tap() }
    }

    override func tearDown() {
        app.terminate()
        if let originalAppearance {
            XCUIDevice.shared.appearance = originalAppearance
        }
        super.tearDown()
    }

    func testCaptureScreens() async throws {
        shoot("settings")

        app.tabBars.buttons["Inbox"].tap()
        _ = app.staticTexts["Call the dentist"].waitForExistence(timeout: 5)
        shoot("inbox")

        app.tabBars.buttons["Today"].tap()
        pause()
        shoot("today")

        app.tabBars.buttons["Lists"].tap()
        pause()
        shoot("lists")

        let layout = app.buttons["View Options"]
        if layout.exists {
            layout.tap()
            pause()
            shoot("lists-menu")
            let blocks = app.buttons["Blocks"]
            if blocks.exists { blocks.tap() }
            Thread.sleep(forTimeInterval: 1.5)
            shoot("lists-blocks")
            app.swipeUp()
            pause()
            shoot("lists-blocks-scrolled")
            layout.tap()
            let list = app.buttons["List"]
            if list.exists { list.tap() }
            pause()
        }

        for name in ["Groceries", "Work"] {
            let row = app.staticTexts[name].firstMatch
            if name == "Work", environment["SCREENSHOT_TYPE"] == "large" {
                for _ in 0..<5 where !row.isHittable {
                    app.swipeUp()
                    pause()
                }
                XCTAssertTrue(row.isHittable, "Work must be visible to open its list")
            }
            if row.waitForExistence(timeout: 2), row.isHittable {
                row.tap()
                pause()
                shoot("list-\(name.lowercased())")
                if name == "Work", environment["SCREENSHOT_TYPE"] == "large" {
                    let lastTask = app.staticTexts["Prepare work item 20"].firstMatch
                    let lastTaskActions = app.buttons["Actions for Prepare work item 20"]
                    for _ in 0..<15 where !lastTaskActions.isHittable {
                        app.swipeUp()
                        pause()
                    }
                    XCTAssertTrue(lastTask.exists)
                    XCTAssertTrue(lastTask.isHittable)
                    XCTAssertTrue(lastTaskActions.isHittable, "The floating capture button must not cover the last row's actions")
                    XCTAssertFalse(app.staticTexts["Draft the Q1 roadmap"].isHittable)
                    shoot("list-work-scrolled")
                    app.swipeDown()
                    pause()
                }
                app.navigationBars.buttons.firstMatch.tap()
                pause()
            }
        }

        app.tabBars.buttons["Search"].tap()
        pause()
        shoot("search")
    }

    /// Holds each drag over a target so frames recorded outside the test show the previews.
    func testDragHoverStates() async throws {
        app.tabBars.buttons["Lists"].tap()
        pause()
        func hold(_ source: String, to destination: String, dx: CGFloat = 0.4, dy: CGFloat = 0.5, name: String) {
            cell(source).coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
                .press(
                    forDuration: 0.8,
                    thenDragTo: cell(destination).coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy)),
                    withVelocity: .slow,
                    thenHoldForDuration: 3
                )
            Thread.sleep(forTimeInterval: 1)
            shoot(name)
        }
        hold("work", to: "personal", name: "drag-list-into-folder")
        hold("travel", to: "groceries", dy: 0.95, name: "drag-list-out-of-folder")
        hold("reading", to: "work", dy: 0.95, name: "drag-list-within-folder")

        // A launch argument overrides the saved layout, so relaunch to switch.
        app.terminate()
        var arguments = app.launchArguments
        if let index = arguments.firstIndex(of: "-listsLayout") { arguments[index + 1] = "blocks" }
        app.launchArguments = arguments
        app.launch()
        app.tabBars.buttons["Lists"].tap()
        pause()
        shoot("blocks-start")
        hold("work", to: "personal", name: "drag-block-into-folder")
        hold("groceries", to: "fitness", dx: 0.1, name: "drag-block-within-folder")
        hold("travel", to: "personal", dy: 0.1, name: "drag-block-out-of-folder")
    }

    /// Starts directly in the blocks layout, so no layout switch is involved.
    func testBlocksFromLaunch() async throws {
        app.tabBars.buttons["Lists"].tap()
        Thread.sleep(forTimeInterval: 1.5)
        shoot("blocks-launch")
        app.swipeUp()
        pause()
        shoot("blocks-launch-scrolled")
    }

    /// The add-task bar above the keyboard.
    func testComposerScreen() async throws {
        app.tabBars.buttons["Inbox"].tap()
        _ = app.staticTexts["Call the dentist"].waitForExistence(timeout: 5)
        app.buttons["More"].tap()
        app.buttons["Add Item"].tap()
        let field = app.textFields["composer.taskField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        let initialFieldHeight = field.frame.height
        if environment["SCREENSHOT_TYPE"] == "large" {
            let destination = app.descendants(matching: .any)["composer.destination"]
            XCTAssertTrue(destination.waitForExistence(timeout: 3))
            XCTAssertEqual(destination.label, "Adding to Inbox")
            XCTAssertTrue(destination.isHittable)
            XCTAssertGreaterThan(field.frame.width, 200)
        }
        let example = "Pick up dry cleaning after my appointment tomorrow"
        field.typeText(example)
        XCTAssertEqual(field.value as? String, example)
        XCTAssertTrue(field.isHittable)
        if environment["SCREENSHOT_TYPE"] == "large" {
            XCTAssertGreaterThan(field.frame.height, initialFieldHeight)
        }
        pause()
        shoot(environment["SCREENSHOT_TYPE"] == "large" ? "composer-large-multiline" : "composer")
    }

    func testSheetScreens() async throws {
        app.tabBars.buttons["Settings"].tap()
        pause()
        app.swipeUp()
        pause()
        shoot("settings-bottom")

        app.tabBars.buttons["Today"].tap()
        pause()

        let capture = app.buttons["Quick Capture"]
        if capture.waitForExistence(timeout: 3) {
            capture.tap()
            pause()
            shoot("capture-empty")
            app.typeText("Buy milk tomorrow at 5pm")
            pause()
            shoot("capture-typed")
            app.buttons["Add"].tap()
            Thread.sleep(forTimeInterval: 1.5)
            let parsedTask = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS[c] %@", "Buy milk"))
                .firstMatch
            XCTAssertTrue(parsedTask.waitForExistence(timeout: 3))
            XCTAssertTrue(parsedTask.label.contains("Tomorrow"), parsedTask.label)
            XCTAssertFalse(parsedTask.label.localizedCaseInsensitiveContains("tomorrow at 5pm"), parsedTask.label)
            shoot("capture-result")
            app.buttons["Done"].tap()
            pause()
        }

        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to Priya'")).firstMatch
        if row.waitForExistence(timeout: 3) {
            row.tap()
            pause()
            shoot("editor")
            let tomorrow = app.buttons["Due Tomorrow"]
            if tomorrow.exists {
                tomorrow.tap()
                pause()
                shoot("editor-edited")
            }
            app.buttons["Cancel"].tap()
            pause()
            shoot("editor-discard")
            if app.buttons["Keep Editing"].exists { app.buttons["Keep Editing"].tap() }
            pause()
            app.swipeUp()
            pause()
            shoot("editor-bottom")
        }
    }

    private func cell(_ id: String) -> XCUIElement {
        app.cells["organization-row-\(id)"]
    }

    private func pause() {
        Thread.sleep(forTimeInterval: 0.7)
    }

    private func shoot(_ name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let directory = screenshotDirectory else { return }
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try screenshot.pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
        } catch {
            XCTFail("Could not save screenshot \(name) to \(directory): \(error)")
        }
    }

    private func resetFixture() async throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixturePort)/reset")))
        request.httpMethod = "POST"
        var fixtureOptions: [String: Any] = ["demo": true]
        if environment["SCREENSHOT_TYPE"] == "large" { fixtureOptions["detailLong"] = true }
        request.httpBody = try JSONSerialization.data(withJSONObject: fixtureOptions)
        _ = try await URLSession.shared.data(for: request)
    }
}
