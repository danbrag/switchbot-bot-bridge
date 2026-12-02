import Foundation
import XCTest
@testable import BotController

final class CoordinatorTests: XCTestCase {
    @MainActor
    func testDiscoveryVerificationDoesNotWriteAndRelinkPreservesPersistentID() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let candidate = fixture.mock.candidates[1]
        try await fixture.coordinator.save(candidate, labels: nil, replacing: fixture.id)
        let saved = try fixture.record()
        XCTAssertEqual(saved.id, fixture.id)
        XCTAssertEqual(saved.peripheralID, candidate.id)
        XCTAssertEqual(saved.labels.name, "Test Bot")
        XCTAssertTrue(fixture.mock.writes.isEmpty)
        XCTAssertNil(saved.latestAttempt)
    }

    @MainActor
    func testPersistenceAndPressAndInfoPreserveLastAcknowledgment() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let on = try await fixture.send(.on)
        XCTAssertEqual(on.outcome, .acknowledged)
        XCTAssertEqual(on.rawReply, MockBluetooth.onPacket)
        XCTAssertEqual(on.status, 0x01)
        XCTAssertEqual(on.timing?.connectionMS, 250)
        XCTAssertEqual(on.timing?.acknowledgmentMS, 62)

        let lastOn = try XCTUnwrap(fixture.record().lastAcknowledged)
        let press = try await fixture.send(.press)
        let info = try await fixture.send(.info)
        XCTAssertEqual(press.outcome, .acknowledged)
        XCTAssertEqual(info.outcome, .acknowledged)
        let reopened = try fixture.record()
        XCTAssertEqual(reopened.lastAcknowledged, lastOn)
        XCTAssertEqual(reopened.latestPhysicalUncertainty, press)
        XCTAssertEqual(reopened.history.map(\.action), [.info, .press, .on])
        XCTAssertEqual(reopened.lastInfo?.info.firmware, "6.6")

        _ = try await fixture.send(.off)
        XCTAssertEqual(try fixture.record().lastAcknowledged?.direction, .off)
        XCTAssertNil(try fixture.record().latestPhysicalUncertainty)
    }

    @MainActor
    func testTimeoutBeforeAndAfterWriteAndNoAutomaticRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.send(.on)
        let before = try fixture.record().lastAcknowledged
        fixture.mock.scenario = .beforeWriteTimeout
        let notSent = try await fixture.send(.off)
        XCTAssertEqual(notSent.outcome, .notSent)
        XCTAssertNil(try fixture.record().latestPhysicalUncertainty)
        fixture.mock.scenario = .afterWriteTimeout
        let ambiguous = try await fixture.send(.off)
        XCTAssertEqual(ambiguous.outcome, .unknown)
        XCTAssertEqual(try fixture.record().latestPhysicalUncertainty, ambiguous)
        fixture.mock.scenario = .normal
        _ = try await fixture.send(.info)
        XCTAssertEqual(try fixture.record().latestPhysicalUncertainty, ambiguous)
        XCTAssertEqual(try fixture.record().lastAcknowledged, before)
        XCTAssertEqual(fixture.mock.writes, [.on, .off, .info])
    }

    @MainActor
    func testMalformedResponseAndDisconnectAfterWriteRemainUnknown() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.mock.scenario = .malformed
        let malformed = try await fixture.send(.on)
        XCTAssertEqual(malformed.outcome, .unknown)
        XCTAssertEqual(malformed.rawReply, Data([0x01, 0x64, 0x42, 0x64]))
        fixture.mock.scenario = .disconnectAfterWrite
        let disconnected = try await fixture.send(.off)
        XCTAssertEqual(disconnected.outcome, .unknown)
        XCTAssertNil(try fixture.record().lastAcknowledged)
        XCTAssertEqual(fixture.mock.writes, [.on, .off])
    }

    @MainActor
    func testAuthenticationRejectionPreservesAcknowledgmentAndBlocksFurtherWrites() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.send(.on)
        fixture.mock.scenario = .rejected
        let rejected = try await fixture.send(.off)
        XCTAssertEqual(rejected.outcome, .rejected)
        XCTAssertEqual(rejected.status, 0x09)
        XCTAssertTrue(rejected.message?.contains("authentication") == true)
        let blocked = try await fixture.send(.off)
        XCTAssertEqual(blocked.outcome, .notSent)
        XCTAssertEqual(try fixture.record().lastAcknowledged?.direction, .on)
        XCTAssertEqual(fixture.mock.writes, [.on, .off])
    }

    @MainActor
    func testCancellationBeforeWriteDoesNotSend() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let task = Task { try await fixture.send(.on) }
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result.outcome, .notSent)
        XCTAssertTrue(fixture.mock.writes.isEmpty)
    }

    @MainActor
    func testCancellationAfterWriteAndConcurrentCoordinators() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.mock.delay = .milliseconds(200)
        let other = CommandCoordinator(store: DeviceStore(directory: fixture.store.directory), transport: MockBluetooth())
        let task = Task { try await fixture.send(.on) }
        await withCheckedContinuation { continuation in
            fixture.mock.onWrite = { continuation.resume() }
        }
        let active = try fixture.record()
        XCTAssertEqual(active.latestAttempt?.outcome, .possiblySent)
        try fixture.store.recoverIfIdle()
        XCTAssertEqual(try fixture.record().latestAttempt?.outcome, .possiblySent)
        for coordinator in [fixture.coordinator, other] {
            do {
                _ = try await coordinator.send(.off, to: fixture.id, source: .shortcut)
                XCTFail("Concurrent command was accepted")
            } catch StoreError.busy {
                // The second instance must hit the same filesystem lease.
            }
        }
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result.outcome, .unknown)
        XCTAssertEqual(fixture.mock.writes, [.on])
    }

    @MainActor
    func testForegroundAccessMustStillBeValidImmediatelyBeforeWrite() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var checks = 0
        var possibleWrites = 0
        let result = try await fixture.coordinator.send(.on, to: fixture.id, source: .shortcut,
                                                        onPossibleWrite: { possibleWrites += 1 }) {
            checks += 1
            if checks == 2 { throw TransportFault.openApp }
        }
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(possibleWrites, 0)
        XCTAssertEqual(result.outcome, .notSent)
        XCTAssertTrue(fixture.mock.writes.isEmpty)
    }

    @MainActor
    func testCrashRecoveryDistinguishesPreparingFromPossiblySent() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.send(.on)
        let original = try fixture.record().lastAcknowledged
        let (_, preparing) = try fixture.store.begin(fixture.id, action: .off, source: .simulation)
        let reopened = DeviceStore(directory: fixture.store.directory)
        try reopened.recoverIfIdle()
        XCTAssertEqual(try fixture.record().latestAttempt?.id, preparing.id)
        XCTAssertEqual(try fixture.record().latestAttempt?.outcome, .notSent)

        let (_, possible) = try fixture.store.begin(fixture.id, action: .off, source: .simulation)
        try fixture.store.markPossibleWrite(fixture.id, attemptID: possible.id)
        try reopened.recoverIfIdle()
        try reopened.recoverIfIdle()
        let restored = try fixture.record()
        XCTAssertEqual(restored.lastAcknowledged, original)
        XCTAssertEqual(restored.latestPhysicalUncertainty?.id, possible.id)
        XCTAssertEqual(restored.latestAttempt?.outcome, .unknown)
        XCTAssertEqual(restored.history.filter { $0.id == possible.id }.count, 1)
    }

    @MainActor
    func testRejectedPressIsUncertainAndCannotReplaceSavedOff() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.send(.off)
        fixture.mock.scenario = .unsupported
        let press = try await fixture.send(.press)
        XCTAssertEqual(press.outcome, .rejected)
        XCTAssertEqual(press.status, 0x05)
        var saved = try fixture.record()
        XCTAssertEqual(saved.lastAcknowledged?.direction, .off)
        XCTAssertEqual(saved.physicalUncertainty, press)
        saved.latestPhysicalUncertainty = nil
        XCTAssertEqual(saved.physicalUncertainty, press)
    }

    @MainActor
    func testDismissWarningPreservesHistoryAndDoesNotHideNewWarning() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.send(.on)
        fixture.mock.scenario = .unsupported
        let press = try await fixture.send(.press)
        try fixture.store.dismissWarning(fixture.id, attemptID: press.id)

        let reopened = try fixture.record()
        XCTAssertEqual(reopened.lastAcknowledged?.direction, .on)
        XCTAssertEqual(reopened.history.first, press)
        XCTAssertEqual(reopened.physicalUncertainty, press)
        XCTAssertEqual(reopened.dismissedWarningIDs, [press.id])

        fixture.mock.scenario = .afterWriteTimeout
        let next = try await fixture.send(.off)
        let updated = try fixture.record()
        XCTAssertEqual(updated.latestPhysicalUncertainty, next)
        XCTAssertFalse(updated.dismissedWarningIDs?.contains(next.id) == true)
    }

    @MainActor
    func testWakeSettingAndFortyFiveSecondBoundary() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let now = Date()
        let (device, attempt) = try fixture.store.begin(fixture.id, action: .on, source: .simulation)
        XCTAssertNil(device.wakeAction(for: .off, at: now))
        try fixture.store.markPossibleWrite(fixture.id, attemptID: attempt.id, date: now)
        _ = try fixture.store.finish(fixture.id, attemptID: attempt.id, reply: .acknowledged(nil),
                                     packet: MockBluetooth.onPacket, timing: nil, errorMessage: nil, responseDate: now)
        try fixture.store.configureWake(fixture.id, tap: .press, delay: 4)
        let saved = try fixture.record()
        XCTAssertEqual(device.wakeDelay, 4)
        XCTAssertEqual(saved.wakeDelay, 4)
        XCTAssertNil(saved.wakeAction(for: .off, at: now.addingTimeInterval(45)))
        XCTAssertEqual(saved.wakeAction(for: .off, at: now.addingTimeInterval(46)), .press)
        XCTAssertNil(saved.wakeAction(for: .info, at: now.addingTimeInterval(46)))
        XCTAssertNil(saved.wakeAction(for: .press, at: now.addingTimeInterval(46)))
        try fixture.store.configureWake(fixture.id, tap: .off, delay: 7)
        let changed = try fixture.record()
        XCTAssertEqual(changed.wakeDelay, 7)
        XCTAssertEqual(changed.wakeAction(for: .on, at: now.addingTimeInterval(46)), .off)
    }

    @MainActor
    func testWakeAndRequestedActionHaveSeparateHistoryAndOnlyOneWake() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.store.configureWake(fixture.id, tap: .press, delay: 4)
        let on = try await fixture.send(.on)
        XCTAssertEqual(on.outcome, .acknowledged)
        XCTAssertEqual(fixture.mock.writes, [.press, .on])
        let saved = try fixture.record()
        XCTAssertEqual(saved.lastAcknowledged?.direction, .on)
        XCTAssertEqual(saved.history.compactMap(\.purpose), [.wake])
        XCTAssertEqual(saved.history.last?.action, .press)
        XCTAssertNil(saved.latestPhysicalUncertainty)
        let off = try await fixture.send(.off)
        XCTAssertEqual(off.outcome, .acknowledged)
        XCTAssertEqual(fixture.mock.writes, [.press, .on, .off])
    }

    @MainActor
    func testFailedWakePreventsRequestedWriteAndKeepsUncertainty() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.store.configureWake(fixture.id, tap: .off, delay: 4)
        fixture.mock.scenario = .afterWriteTimeout
        var possibleWrites = 0
        let result = try await fixture.coordinator.send(.on, to: fixture.id, source: .shortcut,
                                                        onPossibleWrite: { possibleWrites += 1 })
        XCTAssertEqual(result.outcome, .notSent)
        XCTAssertEqual(possibleWrites, 1)
        XCTAssertEqual(fixture.mock.writes, [.off])
        let saved = try fixture.record()
        XCTAssertNil(saved.lastAcknowledged)
        XCTAssertEqual(saved.latestPhysicalUncertainty?.purpose, .wake)
        XCTAssertEqual(saved.latestPhysicalUncertainty?.outcome, .unknown)
        XCTAssertEqual(saved.history.map(\.outcome), [.notSent, .unknown])
    }

    @MainActor
    func testAcknowledgedWakeDoesNotReplacePreviousDirectionWhenCommandCannotRun() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let old = Date().addingTimeInterval(-60)
        let (_, previous) = try fixture.store.begin(fixture.id, action: .on, source: .simulation)
        try fixture.store.markPossibleWrite(fixture.id, attemptID: previous.id, date: old)
        _ = try fixture.store.finish(fixture.id, attemptID: previous.id, reply: .acknowledged(nil),
                                     packet: MockBluetooth.onPacket, timing: nil, errorMessage: nil, responseDate: old)
        try fixture.store.configureWake(fixture.id, tap: .off, delay: 4)
        var checks = 0
        let command = try await fixture.coordinator.send(.off, to: fixture.id, source: .shortcut, checkAccess: {
            checks += 1
            if checks == 3 { throw TransportFault.openApp }
        })
        XCTAssertEqual(command.outcome, .notSent)
        let saved = try fixture.record()
        XCTAssertEqual(saved.wakeTap, .off)
        XCTAssertEqual(saved.lastAcknowledged?.direction, .on)
        XCTAssertEqual(saved.lastAcknowledged?.date, old)
        XCTAssertEqual(saved.latestPhysicalUncertainty?.purpose, .wake)
        XCTAssertEqual(saved.latestPhysicalUncertainty?.outcome, .acknowledged)
        XCTAssertEqual(fixture.mock.writes, [.off])
    }

    @MainActor
    func testManualRecordResetsWakeAndPreservesRealAcknowledgment() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.store.configureWake(fixture.id, tap: .off, delay: 4)
        let past = Date().addingTimeInterval(-60)
        let (_, attempt) = try fixture.store.begin(fixture.id, action: .on, source: .simulation)
        try fixture.store.markPossibleWrite(fixture.id, attemptID: attempt.id, date: past)
        _ = try fixture.store.finish(fixture.id, attemptID: attempt.id, reply: .acknowledged(nil),
                                     packet: MockBluetooth.onPacket, timing: nil, errorMessage: nil, responseDate: past)

        try await fixture.coordinator.recordManualState(.off, for: fixture.id)
        let saved = try fixture.record()
        XCTAssertEqual(saved.lastAcknowledged?.direction, .on)
        XCTAssertEqual(saved.latestManualState?.direction, .off)
        XCTAssertTrue(saved.manualStateTakesPrecedence)
        XCTAssertNil(saved.wakeAction(for: .on, at: Date()))
        XCTAssertTrue(fixture.mock.writes.isEmpty)
        _ = try await fixture.send(.on)
        XCTAssertFalse(try fixture.record().manualStateTakesPrecedence)
        XCTAssertEqual(fixture.mock.writes, [.on])
    }

    @MainActor
    func testManualReportSharesStateWithAnotherPhoneAndFailureDoesNotSave() async throws {
        let server = MockManualState()
        let first = try Fixture(sharedState: server)
        let second = try Fixture(sharedState: server)
        defer { first.cleanUp(); second.cleanUp() }
        let sharedID = UUID()
        try first.useSharedBot(sharedID)
        try second.useSharedBot(sharedID)
        try await first.coordinator.recordManualState(.off, for: first.id)
        try await second.coordinator.refreshManualState(for: second.id)
        let original = try first.record().latestManualState
        XCTAssertEqual(try second.record().latestManualState, original)
        XCTAssertEqual(original?.direction, .off)
        XCTAssertTrue(first.mock.writes.isEmpty)
        XCTAssertTrue(second.mock.writes.isEmpty)

        await server.setUnavailable()
        do {
            try await second.coordinator.recordManualState(.on, for: second.id)
            XCTFail("Recorded a shared report after the server failed")
        } catch SharedBotError.unavailable {}
        XCTAssertEqual(try second.record().latestManualState, original)
    }

    @MainActor
    func testFinishSendsDirectionOnlyForAcknowledgedOnOff() async throws {
        let server = MockSharedTiming()
        let fixture = try Fixture(coordination: server)
        defer { fixture.cleanUp() }
        try fixture.useSharedBot(UUID())
        _ = try await fixture.send(.on)   // wake tap (OFF) then ON
        _ = try await fixture.send(.press)
        _ = try await fixture.send(.info)
        let reports = await server.finished
        XCTAssertEqual(reports.map(\.direction), [.on, nil])
        XCTAssertEqual(reports.map(\.possibleWrite), [true, true])
        XCTAssertEqual(try fixture.record().lastSharedConfirmationRequestID, reports[0].requestID)
    }

    @MainActor
    func testRejectedWakeTapSendsNoDirection() async throws {
        let server = MockSharedTiming()
        let fixture = try Fixture(coordination: server)
        defer { fixture.cleanUp() }
        try fixture.useSharedBot(UUID())
        fixture.mock.scenario = .rejected
        _ = try await fixture.send(.on)
        let reports = await server.finished
        XCTAssertEqual(reports.map(\.direction), [nil])
        XCTAssertNil(try fixture.record().lastSharedConfirmationRequestID)
    }

    @MainActor
    func testOwnSharedConfirmationIsIgnoredAndAnotherPhonesBecomesLastKnown() async throws {
        let timing = MockSharedTiming()
        let state = MockManualState()
        let fixture = try Fixture(coordination: timing, sharedState: state)
        defer { fixture.cleanUp() }
        let sharedID = UUID()
        try fixture.useSharedBot(sharedID)
        _ = try await fixture.send(.on)
        let finished = await timing.finished
        let own = try XCTUnwrap(finished.first?.requestID)

        await state.setConfirmation(SharedConfirmation(direction: .on, date: Date().addingTimeInterval(5), requestID: own),
                                    for: sharedID)
        try await fixture.coordinator.refreshManualState(for: fixture.id)
        var saved = try fixture.record()
        XCTAssertNotNil(saved.sharedConfirmation)
        XCTAssertNil(saved.otherDeviceConfirmation)
        XCTAssertEqual(saved.lastKnown?.kind, .thisPhone)

        let newer = Date().addingTimeInterval(60)
        await state.setConfirmation(SharedConfirmation(direction: .off, date: newer, requestID: UUID()), for: sharedID)
        let seen = Date().addingTimeInterval(-30)
        await state.setBridgeSeen(seen, for: sharedID)
        try await fixture.coordinator.refreshManualState(for: fixture.id)
        saved = try fixture.record()
        XCTAssertEqual(saved.lastKnown?.kind, .otherDevice)
        XCTAssertEqual(saved.lastKnown?.direction, .off)
        XCTAssertEqual(LastKnownState(saved).source, "Confirmed by another device · \(friendlyTime(newer))")
        XCTAssertEqual(saved.bridgeSeenAt, seen)
        XCTAssertNil(saved.wakeAction(for: .on, at: newer.addingTimeInterval(10)))
        XCTAssertNotNil(saved.wakeAction(for: .on, at: newer.addingTimeInterval(60)))

        // Relinking to a different shared Bot forgets everything from the old one.
        try fixture.useSharedBot(UUID())
        saved = try fixture.record()
        XCTAssertNil(saved.sharedConfirmation)
        XCTAssertNil(saved.bridgeSeenAt)
        XCTAssertNil(saved.lastSharedConfirmationRequestID)
        XCTAssertNotEqual(saved.lastKnown?.kind, .otherDevice)
    }

    func testStatusWithoutNewFieldsStillParsesAndNewFieldsDo() throws {
        let id = UUID()
        let old = Data(#"{"manual_state":null}"#.utf8)
        let oldDecoded = try JSONDecoder().decode(SharedBotAPI.ManualResponse.self, from: old).status
        XCTAssertEqual(oldDecoded, SharedBotStatus())
        let json = #"{"manual_state":null,"last_confirmed":{"direction":"off","recorded_ms":1700000000000,"request_id":"\#(id.uuidString.lowercased())"},"bridge_seen_ms":1700000001000}"#
        let decoded = try JSONDecoder().decode(SharedBotAPI.ManualResponse.self, from: Data(json.utf8)).status
        XCTAssertEqual(decoded.confirmed, SharedConfirmation(direction: .off, date: Date(timeIntervalSince1970: 1_700_000_000),
                                                            requestID: id))
        XCTAssertEqual(decoded.bridgeSeen, Date(timeIntervalSince1970: 1_700_000_001))
    }

    func testBridgePresenceText() {
        let now = Date()
        XCTAssertNil(bridgePresenceText(nil))
        XCTAssertEqual(bridgePresenceText(now.addingTimeInterval(-20), now: now),
                       "Voice control (Bot Bridge): Online · seen just now")
        XCTAssertEqual(bridgePresenceText(now.addingTimeInterval(-3600), now: now),
                       "Voice control (Bot Bridge): Offline since \(friendlyTime(now.addingTimeInterval(-3600), now: now))")
    }

    func testEnrollmentCodeRoundTripAndRejectsInvalidInput() throws {
        let entry = BotEnrollment(server: "https://timing.example.com", id: UUID(),
                                  token: String(repeating: "ab", count: 32))
        let code = try entry.code()
        XCTAssertEqual(try BotEnrollment.decode("  \(code)\n"), entry)
        XCTAssertThrowsError(try BotEnrollment.decode("bot-controller-v1:bad"))
        let insecure = BotEnrollment(server: "http://timing.example.com", id: entry.id, token: entry.token)
        XCTAssertThrowsError(try BotEnrollment.decode(insecure.code()))
    }

    func testServerSetupCodeFromTheServerCommandLineDecodes() throws {
        // Generated by `api setup-code --server https://Timing.Example.com/` with a test enrollment key.
        let code = "bot-controller-server-v1:eyJzZXJ2ZXIiOiJodHRwczovL1RpbWluZy5FeGFtcGxlLmNvbS8iLCJ0b2tlbiI6ImZjNjcwMmRmYzVkODdhOGRjN2E3YjQyMDBmYjI1MDE4M2RkMWYyMDY1ZDAxMzhjYTk1NWJkNTRiY2M5NmY2OTMifQ"
        let setup = try ServerSetup.decode(" \(code)\n")
        XCTAssertEqual(setup.server.absoluteString, "https://timing.example.com")
        XCTAssertEqual(setup.token, "fc6702dfc5d87a8dc7a7b4200fb250183dd1f2065d0138ca955bd54bcc96f693")
        XCTAssertEqual(try JSONDecoder().decode(ServerSetup.self, from: JSONEncoder().encode(setup)), setup)

        // A per-Bot enrollment code is not a setup code, and the reverse.
        let enrollment = try BotEnrollment(server: "https://timing.example.com", id: UUID(), token: setup.token).code()
        XCTAssertThrowsError(try ServerSetup.decode(enrollment))
        XCTAssertThrowsError(try BotEnrollment.decode(code))
        XCTAssertThrowsError(try ServerSetup.decode("bot-controller-server-v1:bad"))
        func setupCode(server: String) -> String {
            let json = #"{"server":"\#(server)","token":"\#(setup.token)"}"#
            return "bot-controller-server-v1:" + Data(json.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        XCTAssertNoThrow(try ServerSetup.decode(setupCode(server: "https://timing.example.com")))
        XCTAssertThrowsError(try ServerSetup.decode(setupCode(server: "http://timing.example.com")))
    }

    @MainActor
    func testSharedTimingMapsTwoPhonesToTheSameBotWithoutMixingOtherBots() async throws {
        let server = MockSharedTiming()
        let firstPhone = try Fixture(coordination: server)
        let secondPhone = try Fixture(coordination: server)
        let otherBot = try Fixture(coordination: server)
        defer {
            firstPhone.cleanUp()
            secondPhone.cleanUp()
            otherBot.cleanUp()
        }
        let sharedID = UUID()
        try firstPhone.useSharedBot(sharedID)
        try secondPhone.useSharedBot(sharedID)
        try otherBot.useSharedBot(UUID())
        XCTAssertNotEqual(firstPhone.id, secondPhone.id)

        let firstResult = try await firstPhone.send(.on)
        XCTAssertEqual(firstResult.outcome, .acknowledged)
        XCTAssertEqual(firstPhone.mock.writes, [.off, .on])
        let secondResult = try await secondPhone.send(.off)
        XCTAssertEqual(secondResult.outcome, .acknowledged)
        XCTAssertEqual(secondPhone.mock.writes, [.off])
        let thirdResult = try await otherBot.send(.on)
        XCTAssertEqual(thirdResult.outcome, .acknowledged)
        XCTAssertEqual(otherBot.mock.writes, [.off, .on])

        let reports = await server.finished
        let otherID = try XCTUnwrap(try otherBot.record().sharedBot?.sharedID)
        XCTAssertEqual(reports.map(\.sharedID), [sharedID, sharedID, otherID])
        XCTAssertTrue(reports.allSatisfy(\.possibleWrite))
    }

    @MainActor
    func testUnavailableSharedTimingLeavesActuationUnsentAndInfoLocal() async throws {
        let server = MockSharedTiming(claimFault: .unavailable)
        let fixture = try Fixture(coordination: server)
        defer { fixture.cleanUp() }
        try fixture.useSharedBot(UUID())

        let result = try await fixture.send(.on)
        XCTAssertEqual(result.outcome, .notSent)
        XCTAssertTrue(result.message?.contains("shared timing server") == true)
        XCTAssertTrue(fixture.mock.writes.isEmpty)
        let info = try await fixture.send(.info)
        XCTAssertEqual(info.outcome, .acknowledged)
        XCTAssertEqual(fixture.mock.writes, [.info])
        let claimCount = await server.claimCount
        XCTAssertEqual(claimCount, 1)
    }

    @MainActor
    func testExpiredSharedReservationNeverReachesTheWire() async throws {
        let server = MockSharedTiming(leaseDuration: .zero)
        let fixture = try Fixture(coordination: server)
        defer { fixture.cleanUp() }
        try fixture.useSharedBot(UUID())

        let result = try await fixture.send(.on)
        XCTAssertEqual(result.outcome, .notSent)
        XCTAssertTrue(fixture.mock.writes.isEmpty)
        let reports = await server.finished
        XCTAssertEqual(reports.map(\.possibleWrite), [false])
    }

    @MainActor
    func testSharedFinishFailureKeepsAcknowledgedCommandAndReportsSyncNotice() async throws {
        let server = MockSharedTiming(finishFault: .unavailable)
        let fixture = try Fixture(coordination: server)
        defer { fixture.cleanUp() }
        try fixture.useSharedBot(UUID())

        let result = try await fixture.send(.off)
        XCTAssertEqual(result.outcome, .acknowledged)
        XCTAssertEqual(fixture.mock.writes, [.off, .off])
        let saved = try fixture.record()
        XCTAssertEqual(saved.lastAcknowledged?.direction, .off)
        XCTAssertNotNil(saved.sharedTimingNotice)
    }

    @MainActor
    func testSharedIdentifierCanOnlyLinkOneLocalBotAndEndpointUsesHTTPS() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.useSharedBot(UUID())
        let settings = try XCTUnwrap(try fixture.record().sharedBot)
        try fixture.store.add(peripheralID: UUID(), labels: DeviceLabels(name: "Other Bot"), protected: false)
        let other = try XCTUnwrap(fixture.store.devices().first(where: { $0.id != fixture.id }))
        XCTAssertThrowsError(try fixture.store.configureSharedBot(other.id, settings: settings)) { error in
            guard case StoreError.duplicateSharedBot = error else { return XCTFail("Unexpected error: \(error)") }
        }

        XCTAssertEqual(try SharedBotSettings.serverURL("https://EXAMPLE.COM:443/").absoluteString, "https://example.com")
        XCTAssertThrowsError(try SharedBotSettings.serverURL("http://example.com"))
        XCTAssertEqual(try SharedBotSettings.serverURL(" Timing.Example.com/ ").absoluteString, "https://timing.example.com")
        XCTAssertEqual(try SharedBotSettings.serverURL("timing.example.com:8443").absoluteString,
                       "https://timing.example.com:8443")
        XCTAssertThrowsError(try SharedBotSettings.serverURL(""))
        XCTAssertThrowsError(try SharedBotSettings.serverURL("https://user@example.com"))
        XCTAssertThrowsError(try SharedBotSettings.serverURL("https://example.com?token=hidden"))
    }

    @MainActor
    func testHistoryBoundAndPerDeviceIndependence() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.store.add(peripheralID: UUID(), labels: DeviceLabels(name: "Second Bot"), protected: false)
        _ = try await fixture.send(.off)
        for _ in 0..<41 { _ = try await fixture.send(.info) }
        let device = try fixture.record()
        XCTAssertEqual(device.lastAcknowledged?.direction, .off)
        XCTAssertEqual(device.history.count, 40)
        XCTAssertTrue(device.history.allSatisfy { $0.action == .info })
        let second = try XCTUnwrap(fixture.store.devices().first { $0.id != device.id })
        XCTAssertNil(second.lastAcknowledged)
        XCTAssertTrue(second.history.isEmpty)
        try fixture.store.rename(second.id, labels: DeviceLabels(name: "Renamed", room: "Office"))
        XCTAssertEqual(try fixture.store.devices().last?.labels.name, "Renamed")
        try fixture.store.remove(second.id)
        XCTAssertEqual(try fixture.store.devices().map(\.id), [fixture.id])
    }
}

@MainActor
private struct Fixture {
    let store: DeviceStore
    let mock: MockBluetooth
    let coordinator: CommandCoordinator
    let id: UUID

    init(coordination: any SharedBotCoordinating = SharedBotAPI(),
         sharedState: any SharedBotStateManaging = SharedBotAPI()) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = DeviceStore(directory: directory)
        mock = MockBluetooth()
        mock.delay = .zero
        coordinator = CommandCoordinator(store: store, transport: mock, wakePause: .zero, coordination: coordination,
                                         sharedState: sharedState)
        try store.add(peripheralID: mock.candidates[0].id, labels: DeviceLabels(name: "Test Bot"), protected: false)
        id = try XCTUnwrap(store.devices().first?.id)
    }

    func useSharedBot(_ sharedID: UUID) throws {
        let endpoint = try SharedBotSettings.serverURL("https://timing.example.com")
        _ = try store.configureSharedBot(id, settings: SharedBotSettings(server: endpoint, sharedID: sharedID,
                                                                        credentialID: UUID()))
        try store.configureWake(id, tap: .off, delay: 4)
    }

    func send(_ action: BotAction) async throws -> CommandAttempt {
        try await coordinator.send(action, to: id, source: .simulation)
    }

    func record() throws -> DeviceRecord {
        try XCTUnwrap(DeviceStore(directory: store.directory).devices().first { $0.id == id })
    }

    func cleanUp() { try? FileManager.default.removeItem(at: store.directory) }
}


private actor MockSharedTiming: SharedBotCoordinating {
    struct Completion: Sendable {
        let sharedID: UUID
        let possibleWrite: Bool
        let direction: BotDirection?
        let requestID: UUID
    }

    private let claimFault: SharedBotError?
    private let finishFault: SharedBotError?
    private let leaseDuration: Duration
    private var recent: Set<UUID> = []
    private(set) var claimCount = 0
    private(set) var finished: [Completion] = []

    init(claimFault: SharedBotError? = nil, finishFault: SharedBotError? = nil,
         leaseDuration: Duration = .seconds(90)) {
        self.claimFault = claimFault
        self.finishFault = finishFault
        self.leaseDuration = leaseDuration
    }

    func claim(_ settings: SharedBotSettings) throws -> SharedBotLease {
        claimCount += 1
        if let claimFault { throw claimFault }
        return SharedBotLease(requestID: UUID(), recentActivity: recent.contains(settings.sharedID),
                              deadline: ContinuousClock.now + leaseDuration)
    }

    func finish(_ settings: SharedBotSettings, lease: SharedBotLease, possibleWrite: Bool,
                direction: BotDirection?) throws {
        finished.append(Completion(sharedID: settings.sharedID, possibleWrite: possibleWrite,
                                   direction: direction, requestID: lease.requestID))
        if let finishFault { throw finishFault }
        if possibleWrite { recent.insert(settings.sharedID) }
    }
}


private actor MockManualState: SharedBotStateManaging {
    private var reports: [UUID: ManualBotState] = [:]
    private var confirmations: [UUID: SharedConfirmation] = [:]
    private var bridge: [UUID: Date] = [:]
    private var unavailable = false

    func setConfirmation(_ confirmation: SharedConfirmation, for id: UUID) { confirmations[id] = confirmation }
    func setBridgeSeen(_ date: Date, for id: UUID) { bridge[id] = date }

    func setUnavailable() { unavailable = true }

    func status(_ settings: SharedBotSettings) -> SharedBotStatus {
        SharedBotStatus(manual: reports[settings.sharedID], confirmed: confirmations[settings.sharedID],
                        bridgeSeen: bridge[settings.sharedID])
    }

    func watch(_ settings: SharedBotSettings, cursor: String?) -> (status: SharedBotStatus, cursor: String)? { nil }

    func recordManualState(_ direction: BotDirection, id: UUID, settings: SharedBotSettings) throws -> ManualBotState {
        if unavailable { throw SharedBotError.unavailable }
        let report = ManualBotState(id: id, direction: direction, date: Date())
        reports[settings.sharedID] = report
        return report
    }
}

final class ToastTests: XCTestCase {
    @MainActor
    func testConfirmSetsAndClearsTheToast() async throws {
        let model = AppModel(store: nil, coordinator: nil, discovery: MockBluetooth(), simulated: true,
                             persistSetup: false)
        model.confirm("Saved")
        XCTAssertEqual(model.toast, "Saved")
        try await Task.sleep(for: .seconds(3))
        XCTAssertNil(model.toast)
    }
}
