import XCTest

/// Walks the main screens against the demo fixture and saves PNGs for visual review.
/// Set SCREENSHOT_DIR to choose where they go; SCREENSHOT_STYLE=dark and SCREENSHOT_TYPE=large change the look.
@MainActor
final class ScreenshotTests: XCTestCase {
    private let app = XCUIApplication()
    private let environment = ProcessInfo.processInfo.environment
    private var fixturePort: String { environment["FIXTURE_PORT"] ?? "18092" }
    private var screenshotDirectory: String? {
        environment["SCREENSHOT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    }

    override func setUp() async throws {
        try XCTSkipUnless(screenshotDirectory != nil, "Screenshots only run when SCREENSHOT_DIR is set")
        continueAfterFailure = true
        try await resetFixture()
        var arguments = ["-serverURL", "http://127.0.0.1:\(fixturePort)"]
        if environment["SCREENSHOT_STYLE"] == "dark" { arguments += ["-UIUserInterfaceStyle", "Dark"] }
        if environment["SCREENSHOT_TYPE"] == "large" {
            arguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        }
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
            pause()
            shoot("lists-blocks")
            layout.tap()
            let list = app.buttons["List"]
            if list.exists { list.tap() }
            pause()
        }

        for name in ["Groceries", "Work"] {
            let row = app.staticTexts[name].firstMatch
            if row.waitForExistence(timeout: 2) {
                row.tap()
                pause()
                shoot("list-\(name.lowercased())")
                app.navigationBars.buttons.firstMatch.tap()
                pause()
            }
        }

        app.tabBars.buttons["Search"].tap()
        pause()
        shoot("search")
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
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }

    private func resetFixture() async throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixturePort)/reset")))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["demo": true])
        _ = try await URLSession.shared.data(for: request)
    }
}
