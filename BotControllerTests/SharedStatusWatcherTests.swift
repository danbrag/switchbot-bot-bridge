import Foundation
import XCTest
@testable import BotController

private let cursorA = String(repeating: "a", count: 64)
private let cursorB = String(repeating: "b", count: 64)

/// Replays a script of replies, then cancels the loop.
private actor ScriptedAPI: SharedBotStateManaging {
    enum Step {
        case reply(SharedBotStatus, String)
        case unsupported
        case fail
    }

    private var steps: [Step]
    private(set) var watchCursors: [String?] = []
    private(set) var statusCalls = 0
    private let onExhausted: @Sendable () -> Void

    init(_ steps: [Step], onExhausted: @escaping @Sendable () -> Void) {
        self.steps = steps
        self.onExhausted = onExhausted
    }

    func status(_ settings: SharedBotSettings) throws -> SharedBotStatus {
        statusCalls += 1
        if steps.isEmpty { onExhausted(); throw CancellationError() }
        switch steps.removeFirst() {
        case let .reply(status, _): return status
        default: throw SharedBotError.unavailable
        }
    }

    func watch(_ settings: SharedBotSettings, cursor: String?) throws -> (status: SharedBotStatus, cursor: String)? {
        watchCursors.append(cursor)
        if steps.isEmpty { onExhausted(); throw CancellationError() }
        switch steps.removeFirst() {
        case let .reply(status, next): return (status, next)
        case .unsupported: return nil
        case .fail: throw SharedBotError.unavailable
        }
    }

    func recordManualState(_ direction: BotDirection, id: UUID, settings: SharedBotSettings) throws -> ManualBotState {
        throw SharedBotError.unavailable
    }
}

private actor Recorder {
    private(set) var sleeps: [Duration] = []
    func add(_ duration: Duration) { sleeps.append(duration) }
}

final class SharedStatusWatcherTests: XCTestCase {
    private let settings = SharedBotSettings(server: URL(string: "https://timing.example.com")!,
                                             sharedID: UUID(), credentialID: UUID())

    @MainActor
    private func run(_ steps: [ScriptedAPI.Step]) async -> (api: ScriptedAPI, sleeps: [Duration], applied: [SharedBotStatus]) {
        let recorder = Recorder()
        var applied: [SharedBotStatus] = []
        let box = TaskBox()
        let api = ScriptedAPI(steps) { box.task?.cancel() }
        let watcher = SharedStatusWatcher(settings: settings, api: api, sleep: { await recorder.add($0) },
                                          pollInterval: .seconds(30)) { applied.append($0) }
        let task = Task { await watcher.run() }
        box.task = task
        await task.value
        return (api, await recorder.sleeps, applied)
    }

    func testBackoffDoublesToThirtySeconds() {
        XCTAssertEqual((0..<8).map(SharedStatusWatcher.backoff), [1, 2, 4, 8, 16, 30, 30, 30])
    }

    @MainActor
    func testErrorsBackOffAndSuccessResets() async {
        let ok = SharedBotStatus(bridgeSeen: Date(timeIntervalSince1970: 5))
        let result = await run([.fail, .fail, .fail, .reply(ok, cursorA), .fail, .reply(ok, cursorB)])
        XCTAssertEqual(result.sleeps, [.seconds(1), .seconds(2), .seconds(4), .seconds(1)])
        XCTAssertEqual(result.applied, [ok, ok])
        let cursors = await result.api.watchCursors
        XCTAssertEqual(Array(cursors.prefix(5)), [nil, nil, nil, nil, cursorA])
    }

    @MainActor
    func testUnsupportedServerFallsBackToPollingStatus() async {
        let one = SharedBotStatus(bridgeSeen: Date(timeIntervalSince1970: 1))
        let two = SharedBotStatus(bridgeSeen: Date(timeIntervalSince1970: 2))
        let result = await run([.unsupported, .reply(one, ""), .reply(two, "")])
        XCTAssertEqual(result.applied, [one, two])
        XCTAssertEqual(result.sleeps, [.seconds(30), .seconds(30)])
        let watches = await result.api.watchCursors
        XCTAssertEqual(watches, [nil])
        let polls = await result.api.statusCalls
        XCTAssertEqual(polls, 3)   // two replies, then the exhausted call that cancels
    }

    @MainActor
    func testInstantUnchangedReplyDoesNotSpin() async {
        let status = SharedBotStatus()
        let result = await run([.reply(status, cursorA), .reply(status, cursorA)])
        XCTAssertEqual(result.sleeps, [.seconds(1)])
    }

    /// Works whether or not this host may use the App Group: a refused group write falls back, never loses data.
    func testKeychainRoundTripMigrationAndDelete() throws {
        let account = UUID().uuidString
        defer { SharedBotCredentials.delete(account: account) }
        let data = Data("token".utf8)
        try SharedBotCredentials.saveData(data, account: account)
        XCTAssertEqual(SharedBotCredentials.readData(account: account), data)
        SharedBotCredentials.migrateToGroup(accounts: [account])
        XCTAssertEqual(SharedBotCredentials.readData(account: account), data)
        SharedBotCredentials.delete(account: account)
        XCTAssertNil(SharedBotCredentials.readData(account: account))
    }

    func testCursorValidation() {
        XCTAssertTrue(SharedBotAPI.isValidCursor(cursorA))
        XCTAssertFalse(SharedBotAPI.isValidCursor(String(repeating: "A", count: 64)))
        XCTAssertFalse(SharedBotAPI.isValidCursor("abc"))
        XCTAssertFalse(SharedBotAPI.isValidCursor(String(repeating: "g", count: 64)))
    }

    func testWatchResponseParsesStatusAndCursor() throws {
        let json = #"{"manual_state":null,"last_confirmed":null,"bridge_seen_ms":1700000001000,"cursor":"\#(cursorA)"}"#
        let status = try JSONDecoder().decode(SharedBotAPI.ManualResponse.self, from: Data(json.utf8)).status
        XCTAssertEqual(status.bridgeSeen, Date(timeIntervalSince1970: 1_700_000_001))
    }

    func testMockServerWatchReturnsAtOnceOnNewCursorAndWakesOnChange() async throws {
        let server = MockSharedServer(delay: .zero, watchTimeout: .seconds(5))
        guard let first = try await server.watch(settings, cursor: nil) else { return XCTFail("watch returned nil") }
        XCTAssertTrue(SharedBotAPI.isValidCursor(first.cursor))
        let settings = settings, cursor = first.cursor
        let waiting = Task { try await server.watch(settings, cursor: cursor) }
        try await Task.sleep(for: .milliseconds(200))
        _ = try await server.recordManualState(.on, id: UUID(), settings: settings)
        guard let changed = try await waiting.value else { return XCTFail("watch returned nil") }
        XCTAssertNotEqual(changed.cursor, first.cursor)
        XCTAssertEqual(changed.status.manual?.direction, .on)
    }

    func testMockServerWatchTimesOutUnchanged() async throws {
        let server = MockSharedServer(delay: .zero, watchTimeout: .milliseconds(150))
        guard let first = try await server.watch(settings, cursor: nil) else { return XCTFail("watch returned nil") }
        guard let again = try await server.watch(settings, cursor: first.cursor) else { return XCTFail("watch returned nil") }
        XCTAssertEqual(again.cursor, first.cursor)
    }
}

private final class TaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
}
