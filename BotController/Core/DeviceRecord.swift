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

enum WakeTap: String, Codable, Sendable {
    case press, off

    var action: BotAction { self == .press ? .press : .off }
}

enum AttemptPurpose: String, Codable, Sendable {
    case wake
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
    var purpose: AttemptPurpose?

    var title: String { purpose == .wake ? "Wake tap" : action.title }

    var physicalNotice: String {
        switch outcome {
        case .unknown: "\(title) outcome unknown"
        case .rejected: "\(title) rejected. Physical state may have changed"
        default: "\(title) may have changed physical state"
        }
    }

    var status: UInt8? { rawReply?.first }
    var isPending: Bool { outcome == .preparing || outcome == .possiblySent }
}

struct AcknowledgedDirection: Codable, Equatable, Sendable {
    let direction: BotDirection
    let date: Date
    let source: CommandSource
}

struct ManualBotState: Codable, Equatable, Sendable {
    let id: UUID
    let direction: BotDirection
    let date: Date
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
    static let defaultWakeDelay = 4
    static let wakeDelayRange = 1...10

    let id: UUID
    var peripheralID: UUID
    var labels: DeviceLabels
    var requiresAuthentication: Bool
    var lastAcknowledged: AcknowledgedDirection?
    var latestAttempt: CommandAttempt?
    var history: [CommandAttempt] = []
    var lastInfo: InfoSnapshot?
    var wakeTap: WakeTap?
    var configuredWakeDelay: Int?
    var lastActuationWriteAt: Date?
    var dismissedWarningIDs: Set<UUID>?
    var sharedBot: SharedBotSettings?
    var sharedTimingNotice: String?
    var manualState: ManualBotState?
    var sharedManualState: ManualBotState?
    // Retained independently of the bounded history. Info and failed writes cannot hide it.
    var latestPhysicalUncertainty: CommandAttempt?

    var wakeDelay: Int {
        min(max(configuredWakeDelay ?? Self.defaultWakeDelay, Self.wakeDelayRange.lowerBound),
            Self.wakeDelayRange.upperBound)
    }

    var latestManualState: ManualBotState? {
        [manualState, sharedManualState].compactMap { $0 }.max { $0.date < $1.date }
    }

    var manualStateTakesPrecedence: Bool {
        (latestManualState?.date ?? .distantPast) > (lastAcknowledged?.date ?? .distantPast)
    }

    var physicalUncertainty: CommandAttempt? {
        let lastObservation = max(lastAcknowledged?.date ?? .distantPast, latestManualState?.date ?? .distantPast)
        let latest = latestPhysicalUncertainty.flatMap { attempt in
            (attempt.finishedAt ?? attempt.startedAt) > lastObservation ? attempt : nil
        }
        // Recover a rejected PRESS from versions that only flagged successful or
        // unknown PRESS outcomes.
        let cutoff = max(lastObservation, latest?.finishedAt ?? .distantPast)
        return history.first {
            $0.action == .press && $0.outcome == .rejected && ($0.finishedAt ?? $0.startedAt) > cutoff
        } ?? latest
    }

    func wakeAction(for action: BotAction, at date: Date) -> BotAction? {
        guard let wakeTap, action.direction != nil else { return nil }
        // Older records predate the explicit write timestamp.
        let legacyDate = history.first { $0.action != .info &&
            [.acknowledged, .rejected, .unknown].contains($0.outcome) }?.finishedAt
        let legacyDates = [legacyDate, lastAcknowledged?.date, latestPhysicalUncertainty?.finishedAt]
        let lastWrite = lastActuationWriteAt ?? legacyDates.compactMap { $0 }.max()
        let previous = [lastWrite, latestManualState?.date].compactMap { $0 }.max()
        let idle = previous.map { date.timeIntervalSince($0) > 45 } ?? true
        return idle ? wakeTap.action : nil
    }

    mutating func complete(_ attempt: CommandAttempt, info: BotInfo?) {
        latestAttempt = attempt
        history.insert(attempt, at: 0)
        if history.count > 40 { history.removeLast(history.count - 40) }

        if attempt.outcome == .acknowledged, let date = attempt.finishedAt {
            if attempt.purpose != .wake, let direction = attempt.action.direction {
                lastAcknowledged = AcknowledgedDirection(direction: direction, date: date, source: attempt.source)
                latestPhysicalUncertainty = nil
            }
            if let info { lastInfo = InfoSnapshot(info: info, date: date) }
        }
        let separateAction = attempt.action == .press || attempt.purpose == .wake
        // A tested Bot has moved in response to PRESS even with status 0x05.
        let possiblyMoved = separateAction && [.acknowledged, .rejected].contains(attempt.outcome)
        if attempt.action != .info && (attempt.outcome == .unknown || possiblyMoved) {
            latestPhysicalUncertainty = attempt
        }
    }
}
