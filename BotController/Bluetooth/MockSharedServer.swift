#if DEBUG
import CryptoKit
import Foundation

/// In-memory stand-in for the sharing server. Simulation only: nothing leaves the process.
final class MockSharedServer: SharedTimingService, SharedBotCoordinating, SharedBotStateManaging, @unchecked Sendable {
    static let password = "simulate"
    static let address = "https://sharing.example.com"

    private let lock = NSLock()
    private var lastActivity: [UUID: Date] = [:]
    private var manual: [UUID: ManualBotState] = [:]
    private var confirmed: [UUID: SharedConfirmation] = [:]
    private var bridgeSeen: [UUID: Date] = [:]
    private let delay: Duration
    private let watchTimeout: Duration

    init(delay: Duration = .milliseconds(300), watchTimeout: Duration = .seconds(20)) {
        self.delay = delay
        self.watchTimeout = watchTimeout
    }

    private static func token() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    func signIn(server: URL, password: String) async throws -> ServerSetup {
        try await Task.sleep(for: delay)
        guard password == Self.password else { throw SharedBotError.wrongPassword }
        return ServerSetup(server: server, token: Self.token())
    }

    func checkSetup(_ setup: ServerSetup) async throws {
        try await Task.sleep(for: delay)
    }

    func createSharedBot(_ setup: ServerSetup) async throws -> BotEnrollment {
        try await Task.sleep(for: delay)
        return BotEnrollment(server: setup.server.absoluteString, id: UUID(), token: Self.token())
    }

    func verify(_ settings: SharedBotSettings, token: String) async throws {
        try await Task.sleep(for: delay)
    }

    func claim(_ settings: SharedBotSettings) async throws -> SharedBotLease {
        let recent = lock.withLock { lastActivity[settings.sharedID] }.map { Date().timeIntervalSince($0) <= 45 } ?? false
        return SharedBotLease(requestID: UUID(), recentActivity: recent, deadline: .now + .seconds(30))
    }

    func finish(_ settings: SharedBotSettings, lease: SharedBotLease, possibleWrite: Bool,
                direction: BotDirection?) async throws {
        guard possibleWrite else { return }
        let now = Date()
        lock.withLock {
            lastActivity[settings.sharedID] = now
            if let direction {
                confirmed[settings.sharedID] = SharedConfirmation(direction: direction, date: now,
                                                                  requestID: lease.requestID)
            }
        }
    }

    func status(_ settings: SharedBotSettings) async throws -> SharedBotStatus {
        lock.withLock {
            SharedBotStatus(manual: manual[settings.sharedID], confirmed: confirmed[settings.sharedID],
                            bridgeSeen: bridgeSeen[settings.sharedID])
        }
    }

    private static func cursor(_ status: SharedBotStatus) -> String {
        let text = "\(status.manual?.id.uuidString ?? "-")|\(status.confirmed?.requestID.uuidString ?? "-")"
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Returns at once when the state differs from the cursor, otherwise after the timeout or a change.
    func watch(_ settings: SharedBotSettings, cursor: String?) async throws -> (status: SharedBotStatus, cursor: String)? {
        let deadline = ContinuousClock.now + watchTimeout
        while true {
            let current = try await status(settings)
            let next = Self.cursor(current)
            if next != cursor || ContinuousClock.now >= deadline { return (current, next) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Test hook: pretend the Bot Bridge checked in for every shared Bot.
    func setBridgeSeen(_ date: Date?, for sharedID: UUID) {
        lock.withLock { bridgeSeen[sharedID] = date }
    }

    func recordManualState(_ direction: BotDirection, id: UUID, settings: SharedBotSettings) async throws -> ManualBotState {
        try await Task.sleep(for: delay)
        let state = ManualBotState(id: id, direction: direction, date: Date())
        lock.withLock {
            manual[settings.sharedID] = state
            lastActivity[settings.sharedID] = state.date
        }
        return state
    }
}
#endif
