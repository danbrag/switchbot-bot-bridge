import Foundation

enum CommandSource: String, Codable, Sendable {
    case app, shortcut, simulation

    var title: String {
        switch self {
        case .app: "App"
        case .shortcut: "Shortcut"
        case .simulation: "Simulation"
        }
    }
}

enum AttemptOutcome: String, Codable, Sendable {
    case preparing, possiblySent, acknowledged, rejected, notSent, unknown

    var title: String {
        switch self {
        case .preparing, .possiblySent: "In progress"
        case .acknowledged: "Acknowledged"
        case .rejected: "Rejected"
        case .notSent: "Not sent"
        case .unknown: "Outcome unknown"
        }
    }
}

struct CommandTiming: Codable, Equatable, Sendable {
    var connectionMS: Double?
    var acknowledgmentMS: Double?
    var ignoredNotifications = 0
}

struct CommandAttempt: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let action: BotAction
    let source: CommandSource
    let startedAt: Date
    var outcome: AttemptOutcome
    var finishedAt: Date?
    var rawReply: Data?
    var timing: CommandTiming?
    var message: String?

    var status: UInt8? { rawReply?.first }
    var isPending: Bool { outcome == .preparing || outcome == .possiblySent }
}

struct AcknowledgedDirection: Codable, Equatable, Sendable {
    let direction: BotDirection
    let date: Date
    let source: CommandSource
}

struct InfoSnapshot: Codable, Equatable, Sendable {
    let info: BotInfo
    let date: Date
}

struct DeviceLabels: Codable, Equatable, Sendable {
    var name: String
    var room: String = ""
    var onLabel: String = ""
    var offLabel: String = ""

    var trimmed: Self {
        .init(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
              room: room.trimmingCharacters(in: .whitespacesAndNewlines),
              onLabel: onLabel.trimmingCharacters(in: .whitespacesAndNewlines),
              offLabel: offLabel.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

struct DeviceRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var peripheralID: UUID
    var labels: DeviceLabels
    var requiresAuthentication: Bool
    var lastAcknowledged: AcknowledgedDirection?
    var latestAttempt: CommandAttempt?
    var history: [CommandAttempt] = []
    var lastInfo: InfoSnapshot?
    // Retained independently of the bounded history. Info and failed writes cannot hide it.
    var latestPhysicalUncertainty: CommandAttempt?

    mutating func complete(_ attempt: CommandAttempt, info: BotInfo?) {
        latestAttempt = attempt
        history.insert(attempt, at: 0)
        if history.count > 40 { history.removeLast(history.count - 40) }

        if attempt.outcome == .acknowledged, let date = attempt.finishedAt {
            if let direction = attempt.action.direction {
                lastAcknowledged = AcknowledgedDirection(direction: direction, date: date, source: attempt.source)
                latestPhysicalUncertainty = nil
            }
            if let info { lastInfo = InfoSnapshot(info: info, date: date) }
        }
        if attempt.action != .info &&
            (attempt.outcome == .unknown || (attempt.action == .press && attempt.outcome == .acknowledged)) {
            latestPhysicalUncertainty = attempt
        }
    }
}
