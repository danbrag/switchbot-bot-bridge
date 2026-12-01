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
        let wakeToggle = app.switches["wakeAfterIdle"]
        XCTAssertTrue(wakeToggle.exists)
        XCTAssertEqual(wakeToggle.value as? String, "0")
        // SwiftUI Switch exposes the full labeled row. Touch the native thumb at its trailing edge.
        wakeToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let usePress = app.buttons["Use PRESS"]
        if !usePress.waitForExistence(timeout: 3) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.lifetime = .keepAlways
            add(screenshot)
            print(app.debugDescription)
            XCTFail("Wake-command choices did not appear")
            return
        }
        if !usePress.isHittable { app.swipeUp(velocity: .slow) }
        usePress.tap()
        XCTAssertEqual(wakeToggle.value as? String, "1")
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
        app.buttons["Refresh info"].tap()
        let firmware = app.descendants(matching: .any)["firmwareSnapshot"].firstMatch
        let refreshed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND (value == %@ OR label CONTAINS %@)", "6.6", "6.6"),
            object: firmware
        )
        XCTAssertEqual(XCTWaiter.wait(for: [refreshed], timeout: 8), .completed)
        let press = app.buttons["Send PRESS"]
        if !press.isHittable { app.swipeUp(velocity: .slow) }
        press.tap()
        let confirmation = app.alerts["Send PRESS?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Send PRESS"].tap()
        let info = app.staticTexts["Refresh info · Acknowledged"]
        if !info.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["OFF · Acknowledged"].exists)
        let wake = app.staticTexts["Wake tap · Acknowledged"]
        for _ in 0..<3 where !wake.exists {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(wake.exists)
        app.navigationBars.buttons.firstMatch.tap()
        let dismissWarning = app.buttons["dismissWarning"]
        XCTAssertTrue(dismissWarning.waitForExistence(timeout: 5))
        dismissWarning.tap()
        XCTAssertFalse(dismissWarning.exists)
    }

    @MainActor
    func testManualStateChangesTheCardWithoutACommandAttempt() {
        let app = XCUIApplication()
        app.launchArguments = ["--simulate"]
        app.launch()
        let details = app.buttons["History & details"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.tap()
        let report = app.buttons["Record manual state"]
        for _ in 0..<4 where !report.isHittable {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(report.isHittable)
        report.tap()
        app.buttons["Record OFF"].tap()
        app.navigationBars.buttons.firstMatch.tap()
        let acknowledgment = app.descendants(matching: .any)["lastAcknowledgedCommand"].firstMatch
        let reported = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Manually reported", "OFF"),
            object: acknowledgment
        )
        XCTAssertEqual(XCTWaiter.wait(for: [reported], timeout: 5), .completed)
    }

}
