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
        let offReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: off)
        XCTAssertEqual(XCTWaiter.wait(for: [offReady], timeout: 8), .completed)
        off.tap()
        let acknowledgedOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "OFF"),
                                                        object: acknowledgment)
        XCTAssertEqual(XCTWaiter.wait(for: [acknowledgedOff], timeout: 8), .completed)
        app.buttons["botDetails"].tap()
        let refresh = app.buttons["Refresh info"]
        scrollTo(refresh, in: app)
        refresh.tap()
        let firmware = app.descendants(matching: .any)["firmwareSnapshot"].firstMatch
        let refreshed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND (value == %@ OR label CONTAINS %@)", "6.6", "6.6"),
            object: firmware
        )
        XCTAssertEqual(XCTWaiter.wait(for: [refreshed], timeout: 8), .completed)
        let press = app.buttons["Send PRESS"]
        scrollTo(press, in: app)
        press.tap()
        let confirmation = app.alerts["Send PRESS?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Send PRESS"].tap()
        let history = app.buttons["commandHistory"]
        scrollTo(history, in: app)
        history.tap()
        let info = app.staticTexts["Refresh info · Acknowledged"]
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["OFF · Acknowledged"].exists)
        let wake = app.staticTexts["Wake tap · Acknowledged"]
        for _ in 0..<3 where !wake.exists {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(wake.exists)
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        let dismissWarning = app.buttons["dismissWarning"]
        XCTAssertTrue(dismissWarning.waitForExistence(timeout: 5))
        dismissWarning.tap()
        XCTAssertFalse(dismissWarning.exists)
    }

    @MainActor
    func testSetStateFromTheCardShowsSourceAndToast() {
        let app = XCUIApplication()
        app.launchArguments = ["--simulate"]
        app.launch()
        let setState = app.buttons["setStateButton"]
        XCTAssertTrue(setState.waitForExistence(timeout: 5))
        setState.tap()
        let off = app.buttons["setStateOff"]
        XCTAssertTrue(off.waitForExistence(timeout: 5))
        off.tap()
        let toastFound = app.descendants(matching: .any)["toast"].firstMatch.waitForExistence(timeout: 5)
        XCTAssertTrue(toastFound)
        let acknowledgment = app.descendants(matching: .any)["lastAcknowledgedCommand"].firstMatch
        let reported = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Set manually", "OFF"),
            object: acknowledgment
        )
        XCTAssertEqual(XCTWaiter.wait(for: [reported], timeout: 5), .completed)
        // Manual entries never create a command attempt.
        XCTAssertFalse(app.buttons["dismissWarning"].exists)
    }

    @MainActor
    func testConnectToSharingServerFromSettings() {
        let app = XCUIApplication()
        app.launchArguments = ["--simulate"]
        app.launch()
        app.buttons["settingsButton"].tap()
        let connect = app.buttons["connectServer"]
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        connectToSimulatedServer(app)
        XCTAssertTrue(app.buttons["connectDone"].waitForExistence(timeout: 5))
        app.buttons["connectDone"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["serverConnected"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["disconnectServer"].exists)
    }

    @MainActor
    func testStartSharingShowsCodeAndBadge() {
        let app = XCUIApplication()
        app.launchArguments = ["--simulate"]
        app.launch()
        app.buttons["botDetails"].tap()
        let row = app.buttons["sharingRow"]
        scrollTo(row, in: app)
        row.tap()
        app.buttons["connectServer"].tap()
        connectToSimulatedServer(app)
        app.buttons["connectDone"].tap()
        let start = app.buttons["startSharing"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        XCTAssertTrue(app.descendants(matching: .any)["sendSharingCode"].firstMatch.waitForExistence(timeout: 8))
        app.buttons["sharingDone"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["sharingRow"].firstMatch.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["sharedBadge"].firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    private func connectToSimulatedServer(_ app: XCUIApplication) {
        let address = app.textFields["serverAddress"]
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        address.tap()
        address.typeText("https://sharing.example.com")
        let password = app.secureTextFields["serverPassword"]
        password.tap()
        password.typeText("wrong")
        app.buttons["connectButton"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["connectError"].firstMatch.waitForExistence(timeout: 5))
        // The wrong password is kept after a failure, so clear it before retrying.
        password.tap()
        password.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5) + "simulate")
        app.buttons["connectButton"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["connectedMessage"].firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 where !element.exists || !element.isHittable {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(element.isHittable)
    }
}
