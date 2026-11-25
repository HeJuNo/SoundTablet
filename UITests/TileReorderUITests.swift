import XCTest

@MainActor final class TileReorderUITests: XCTestCase {
    override func setUp() async throws { continueAfterFailure = false }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-seedDemo", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["220 Hz"].firstMatch.waitForExistence(timeout: 20))
        sleep(2)
        return app
    }

    /// Reading order in the grid: same row means left of, otherwise above.
    private func isBefore(_ a: XCUIElement, _ b: XCUIElement) -> Bool {
        let fa = a.frame, fb = b.frame
        return abs(fa.minY - fb.minY) < 2 ? fa.minX < fb.minX : fa.minY < fb.minY
    }

    func testArrangeModeDragsATile() {
        let app = launch()
        app.buttons["Arrange"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))

        app.buttons["220 Hz"].firstMatch.press(forDuration: 0.8, thenDragTo: app.buttons["550 Hz"].firstMatch)

        let a = app.buttons["220 Hz"].firstMatch, b = app.buttons["330 Hz"].firstMatch
        let c = app.buttons["550 Hz"].firstMatch
        XCTAssertTrue(isBefore(b, a), "220 Hz did not move after 330 Hz")
        XCTAssertTrue(isBefore(a, c), "220 Hz was not inserted before 550 Hz")
    }

    func testArrangeModeDoesNotPlayTiles() {
        let app = launch()
        app.buttons["Arrange"].tap()
        app.buttons["220 Hz"].firstMatch.tap()
        sleep(1)
        let value = (app.buttons["220 Hz"].firstMatch.value as? String) ?? ""
        XCTAssertFalse(value.contains("Playing"), "a tap in Arrange mode started playback")
    }
}
