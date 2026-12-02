import Foundation
import XCTest
@testable import BotController

final class WidgetStorageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "Migration-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func directory(_ name: String, file: String? = nil) throws -> URL {
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if let file { try Data(file.utf8).write(to: url.appending(path: "devices.json")) }
        return url
    }

    private func text(_ url: URL, _ name: String) -> String? {
        try? String(contentsOf: url.appending(path: name), encoding: .utf8)
    }

    func testLegacyOnlyIsMigratedAndRenamed() throws {
        let legacy = try directory("legacy", file: "[1]")
        let group = try directory("group")
        try DeviceStore.migrateLegacyStore(from: legacy, to: group)
        XCTAssertEqual(text(group, "devices.json"), "[1]")
        XCTAssertNil(text(legacy, "devices.json"))
        XCTAssertEqual(text(legacy, "devices.json.migrated"), "[1]")
    }

    func testExistingGroupFileIsNeverOverwritten() throws {
        let legacy = try directory("legacy", file: "[old]")
        let group = try directory("group", file: "[new]")
        try DeviceStore.migrateLegacyStore(from: legacy, to: group)
        XCTAssertEqual(text(group, "devices.json"), "[new]")
        XCTAssertEqual(text(legacy, "devices.json"), "[old]")
        XCTAssertNil(text(legacy, "devices.json.migrated"))
    }

    func testNeitherFileDoesNothing() throws {
        let legacy = try directory("legacy")
        let group = try directory("group")
        try DeviceStore.migrateLegacyStore(from: legacy, to: group)
        XCTAssertNil(text(group, "devices.json"))
        XCTAssertNil(text(legacy, "devices.json.migrated"))
    }

    func testRerunIsIdempotent() throws {
        let legacy = try directory("legacy", file: "[1]")
        let group = try directory("group")
        try DeviceStore.migrateLegacyStore(from: legacy, to: group)
        try Data("[2]".utf8).write(to: group.appending(path: "devices.json"))
        try DeviceStore.migrateLegacyStore(from: legacy, to: group)
        XCTAssertEqual(text(group, "devices.json"), "[2]")
        XCTAssertEqual(text(legacy, "devices.json.migrated"), "[1]")
    }

    func testCrashAfterCopyLeavesLegacyAndNextRunSkips() throws {
        let legacy = try directory("legacy", file: "[1]")
        let group = try directory("group", file: "[1]")
        try DeviceStore.migrateLegacyStore(from: legacy, to: group)
        XCTAssertEqual(text(legacy, "devices.json"), "[1]")
        XCTAssertEqual(text(group, "devices.json"), "[1]")
    }

    func testMigratedStoreIsReadable() throws {
        let legacyStore = DeviceStore(directory: try directory("legacy"))
        try legacyStore.add(peripheralID: UUID(), labels: DeviceLabels(name: "Shade"), protected: false)
        let group = try directory("group")
        try DeviceStore.migrateLegacyStore(from: legacyStore.directory, to: group)
        XCTAssertEqual(try DeviceStore(directory: group).devices().map(\.labels.name), ["Shade"])
    }

    // MARK: Snapshot

    private func record(_ edit: (inout DeviceRecord) -> Void = { _ in }) -> DeviceRecord {
        var device = DeviceRecord(id: UUID(), peripheralID: UUID(), labels: DeviceLabels(name: "Shade", room: "Den"),
                                  requiresAuthentication: false)
        edit(&device)
        return device
    }

    func testSnapshotWithoutHistoryIsUnknown() {
        let snapshot = BotWidgetSnapshot(record())
        XCTAssertEqual(snapshot.state, .unknown)
        XCTAssertNil(snapshot.stateDate)
        XCTAssertNil(snapshot.source)
        XCTAssertNil(snapshot.pendingTitle)
        XCTAssertNil(snapshot.problem)
        XCTAssertEqual(snapshot.room, "Den")
    }

    func testSnapshotAcknowledgedOn() {
        let date = Date(timeIntervalSince1970: 1000)
        let snapshot = BotWidgetSnapshot(record {
            $0.lastAcknowledged = AcknowledgedDirection(direction: .on, date: date, source: .app)
        })
        XCTAssertEqual(snapshot.state, .on)
        XCTAssertEqual(snapshot.stateDate, date)
        XCTAssertEqual(snapshot.source, .thisPhone)
    }

    func testSnapshotPending() {
        let snapshot = BotWidgetSnapshot(record {
            $0.latestAttempt = CommandAttempt(id: UUID(), action: .off, source: .app, startedAt: Date(),
                                              outcome: .possiblySent)
        })
        XCTAssertEqual(snapshot.pendingTitle, "OFF")
    }

    func testSnapshotFailedAttemptShowsProblem() {
        let snapshot = BotWidgetSnapshot(record {
            var attempt = CommandAttempt(id: UUID(), action: .on, source: .app, startedAt: Date(), outcome: .notSent)
            attempt.finishedAt = Date()
            $0.latestAttempt = attempt
        })
        XCTAssertEqual(snapshot.problem, "ON: Not sent")
        XCTAssertNil(snapshot.pendingTitle)
    }

    func testSnapshotUncertainAttemptShowsPhysicalNotice() {
        let snapshot = BotWidgetSnapshot(record {
            var attempt = CommandAttempt(id: UUID(), action: .on, source: .app, startedAt: Date(), outcome: .unknown)
            attempt.finishedAt = Date()
            $0.latestAttempt = attempt
            $0.latestPhysicalUncertainty = attempt
        })
        XCTAssertEqual(snapshot.problem, "ON outcome unknown")
    }

    func testSnapshotManualReport() {
        let date = Date(timeIntervalSince1970: 2000)
        let snapshot = BotWidgetSnapshot(record {
            $0.manualState = ManualBotState(id: UUID(), direction: .off, date: date)
        })
        XCTAssertEqual(snapshot.state, .off)
        XCTAssertEqual(snapshot.source, .manual)
    }
}
