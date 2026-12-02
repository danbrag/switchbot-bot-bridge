import Foundation

/// Pure display model for the Home Screen widget, derived from a saved Bot.
struct BotWidgetSnapshot: Equatable, Sendable {
    enum State: Equatable, Sendable { case on, off, unknown }
    enum Source: Equatable, Sendable {
        case thisPhone, otherDevice, manual

        var title: String {
            switch self {
            case .thisPhone: "this iPhone"
            case .otherDevice: "another device"
            case .manual: "manual report"
            }
        }
    }

    let id: UUID
    let name: String
    let room: String
    let state: State
    let stateDate: Date?
    let source: Source?
    /// Title of a command still in progress, such as "ON".
    let pendingTitle: String?
    /// Failed or uncertain latest result the owner should check.
    let problem: String?

    init(id: UUID = UUID(), name: String, room: String = "", state: State = .unknown, stateDate: Date? = nil,
         source: Source? = nil, pendingTitle: String? = nil, problem: String? = nil) {
        self.id = id
        self.name = name
        self.room = room
        self.state = state
        self.stateDate = stateDate
        self.source = source
        self.pendingTitle = pendingTitle
        self.problem = problem
    }

    init(_ device: DeviceRecord) {
        var state = State.unknown
        var date: Date?
        var source: Source?
        if let known = device.lastKnown {
            state = known.direction == .on ? .on : .off
            date = known.date
            switch known.kind {
            case .thisPhone: source = .thisPhone
            case .manual: source = .manual
            case .otherDevice: source = .otherDevice
            }
        }
        let attempt = device.latestAttempt
        var problem: String?
        if let uncertainty = device.physicalUncertainty {
            problem = uncertainty.physicalNotice
        } else if let attempt, !attempt.isPending, attempt.action != .info,
                  [.rejected, .notSent, .unknown].contains(attempt.outcome),
                  (attempt.finishedAt ?? attempt.startedAt) > (date ?? .distantPast) {
            problem = "\(attempt.title): \(attempt.outcome.title)"
        }
        self.init(id: device.id, name: device.labels.name, room: device.labels.room, state: state,
                  stateDate: date, source: source,
                  pendingTitle: attempt.flatMap { $0.isPending ? $0.title : nil }, problem: problem)
    }

    static let sample = BotWidgetSnapshot(name: "Window shade", room: "Living room", state: .on,
                                          stateDate: Date(timeIntervalSinceNow: -3600), source: .thisPhone)
}
