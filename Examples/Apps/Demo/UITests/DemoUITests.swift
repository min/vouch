import XCTest

/// Drives the example screens the way a user would: typing, scrolling and tapping in the simulator.
@MainActor
final class DemoUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(payment: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        if let payment { app.launchEnvironment["DEMO_PAYMENT"] = payment }
        app.launch()
        return app
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertAppears(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 8) {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "\(what) did not appear")
    }

    // MARK: Search

    private func runSearch(screen: String) {
        let app = launch()
        app.staticTexts[screen].tap()

        let field = app.searchFields.firstMatch
        assertAppears(field, "search field")
        field.tap()
        field.typeText("swift")

        // Debounce, then the first page.
        assertAppears(app.staticTexts["swift result 0"], "first page")
        snapshot("\(screen) - first page")

        // Scroll until a row from the third page exists: pagination loaded pages 1 and 2.
        let deepRow = app.staticTexts["swift result 45"]
        // Drag within the upper half of the screen, clear of the keyboard and (on SwiftUI) the search
        // field docked above it.
        let dragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let dragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12))
        for _ in 0..<40 where !deepRow.exists {
            dragStart.press(forDuration: 0.05, thenDragTo: dragEnd)
        }
        XCTAssertTrue(deepRow.exists, "third page did not load")
        snapshot("\(screen) - paginated")

        // A different query replaces the results.
        field.tap()
        field.typeText(
            XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue
                + XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue
        )
        field.typeText("none")
        let noResults = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'No results'")).firstMatch
        assertAppears(noResults, "empty state")
        XCTAssertFalse(app.staticTexts["swift result 0"].exists, "old results still shown")
        snapshot("\(screen) - no results")
    }

    func testSearchSwiftUI() {
        runSearch(screen: "Search (SwiftUI)")
    }

    func testSearchUIKit() {
        runSearch(screen: "Search (UIKit)")
    }

    // MARK: Checkout

    private func runChallengedPayment(screen: String) {
        let app = launch(payment: "challenge")
        app.staticTexts[screen].tap()

        // The authorizing state lasts well under a second here; the cancel test asserts on it.
        app.buttons["Pay $42.00"].tap()
        assertAppears(app.staticTexts["Confirm this payment with your bank"], "bank challenge")
        snapshot("\(screen) - challenge")
        app.buttons["Confirm"].tap()

        assertAppears(app.staticTexts["Paid"], "paid state")
        snapshot("\(screen) - paid")
    }

    private func runCancelThenPay(screen: String) {
        let app = launch(payment: "slow")
        app.staticTexts[screen].tap()

        // The first attempt takes five seconds; cancel it.
        app.buttons["Pay $42.00"].tap()
        assertAppears(app.buttons["Cancel"], "cancel button")
        app.buttons["Cancel"].tap()
        assertAppears(app.buttons["Pay $42.00"], "pay button after cancelling")
        XCTAssertFalse(app.staticTexts["Contacting your bank…"].exists)
        snapshot("\(screen) - cancelled")

        // The second attempt is quick and goes through.
        app.buttons["Pay $42.00"].tap()
        assertAppears(app.staticTexts["Paid"], "paid state")

        // Stay past the point where the cancelled first attempt would have answered.
        sleep(6)
        XCTAssertTrue(app.staticTexts["Paid"].exists)
        snapshot("\(screen) - paid after cancel")
    }

    private func runDeclined(screen: String) {
        let app = launch(payment: "declined")
        app.staticTexts[screen].tap()
        app.buttons["Pay $42.00"].tap()
        assertAppears(app.staticTexts["Your card was declined."], "declined message")
        XCTAssertTrue(app.buttons["Pay $42.00"].isEnabled, "cannot pay again after a decline")
        snapshot("\(screen) - declined")
    }

    func testCheckoutSwiftUIChallenge() {
        runChallengedPayment(screen: "Checkout (SwiftUI)")
    }

    func testCheckoutSwiftUICancelThenPay() {
        runCancelThenPay(screen: "Checkout (SwiftUI)")
    }

    func testCheckoutSwiftUIDeclined() {
        runDeclined(screen: "Checkout (SwiftUI)")
    }

    func testCheckoutUIKitChallenge() {
        runChallengedPayment(screen: "Checkout (UIKit)")
    }

    func testCheckoutUIKitCancelThenPay() {
        runCancelThenPay(screen: "Checkout (UIKit)")
    }

    func testCheckoutUIKitDeclined() {
        runDeclined(screen: "Checkout (UIKit)")
    }
}
