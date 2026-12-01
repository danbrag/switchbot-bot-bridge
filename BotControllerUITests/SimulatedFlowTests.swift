import XCTest

final class SimulatedFlowTests: XCTestCase {
    @MainActor
    func testAddBotAndSendCommandsInSimulation() {
        let app = XCUIApplication()
        app.launchArguments = ["--simulate", "--empty"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Simulation · No Bluetooth writes"].exists)

        let find = app.buttons["Find nearby Bots"]
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        find.tap()
        app.buttons["Scan for Bots"].tap()
        let candidate = app.staticTexts["Demo Bot"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        candidate.tap()
        app.buttons["Save"].tap()

        let on = app.buttons["turnBotOn"]
        XCTAssertTrue(on.waitForExistence(timeout: 8))
        on.tap()
        let acknowledgment = app.descendants(matching: .any)["lastAcknowledgedCommand"].firstMatch
        let acknowledgedOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "ON"),
                                                       object: acknowledgment)
        XCTAssertEqual(XCTWaiter.wait(for: [acknowledgedOn], timeout: 8), .completed)

        let off = app.buttons["turnBotOff"]
        XCTAssertTrue(off.isEnabled)
        off.tap()
        let acknowledgedOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "OFF"),
                                                        object: acknowledgment)
        XCTAssertEqual(XCTWaiter.wait(for: [acknowledgedOff], timeout: 8), .completed)
        app.buttons["History & details"].tap()
        XCTAssertTrue(app.staticTexts["OFF · Acknowledged"].waitForExistence(timeout: 5))
        app.buttons["Refresh info"].tap()
        let firmware = app.descendants(matching: .any)["firmwareSnapshot"].firstMatch
        let refreshed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND (value == %@ OR label CONTAINS %@)", "6.6", "6.6"),
            object: firmware
        )
        XCTAssertEqual(XCTWaiter.wait(for: [refreshed], timeout: 8), .completed)
        XCTAssertTrue(app.staticTexts["Refresh info · Acknowledged"].waitForExistence(timeout: 5))
    }
}
