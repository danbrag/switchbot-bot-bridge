import Foundation

@MainActor
final class CommandCoordinator {
    private let store: DeviceStore
    private let transport: any BotTransport
    private let wakePause: Duration?
    private let coordination: any SharedBotCoordinating
    private let sharedState: any SharedBotStateManaging
    private(set) var isBusy = false

    init(store: DeviceStore, transport: any BotTransport, wakePause: Duration? = nil,
         coordination: any SharedBotCoordinating = SharedBotAPI(),
         sharedState: any SharedBotStateManaging = SharedBotAPI()) {
        self.store = store
        self.transport = transport
        self.wakePause = wakePause
        self.coordination = coordination
        self.sharedState = sharedState
    }

    func save(_ bot: NearbyBot, labels: DeviceLabels?, replacing id: UUID?,
              wakeTap: WakeTap? = nil) async throws {
        let lease = try claim()
        defer { release(lease) }
        let report = await transport.run(peripheralID: bot.id, action: nil, beforeWrite: {})
        if let fault = report.fault { throw fault }
        try Task.checkCancellation()
        if let id {
            try store.relink(id, peripheralID: bot.id, protected: bot.advertisement.requiresAuthentication)
        } else if let labels {
            try store.add(peripheralID: bot.id, labels: labels, protected: bot.advertisement.requiresAuthentication,
                          wakeTap: wakeTap)
        } else {
            throw StoreError.emptyName
        }
    }

    func recordManualState(_ direction: BotDirection, for id: UUID) async throws {
        let lease = try claim()
        defer { release(lease) }
        guard let device = try store.devices().first(where: { $0.id == id }) else { throw StoreError.missingDevice }
        let reportID = UUID()
        let state: ManualBotState
        if let settings = device.sharedBot {
            state = try await sharedState.recordManualState(direction, id: reportID, settings: settings)
        } else {
            state = ManualBotState(id: reportID, direction: direction, date: Date())
        }
        try store.recordManualState(id, state: state, shared: device.sharedBot)
    }

    func refreshManualState(for id: UUID) async throws {
        guard let settings = try store.devices().first(where: { $0.id == id })?.sharedBot else { return }
        let status = try await sharedState.status(settings)
        try store.recordSharedStatus(id, status: status, shared: settings)
    }

    func send(_ action: BotAction, to id: UUID, source: CommandSource,
              onPossibleWrite: @escaping @MainActor () -> Void = {},
              checkAccess: @escaping @MainActor () throws -> Void = {}) async throws -> CommandAttempt {
        let lease = try claim()
        defer { release(lease) }
        guard let saved = try store.devices().first(where: { $0.id == id }) else { throw StoreError.missingDevice }
        if action != .info, let settings = saved.sharedBot {
            return try await sendWithSharedTiming(action, to: saved, settings: settings, source: source,
                                                  onPossibleWrite: onPossibleWrite, checkAccess: checkAccess)
        }
        return try await sendSequence(action, to: saved, source: source, recentSharedActivity: false,
                                      onPossibleWrite: onPossibleWrite, checkAccess: checkAccess)
    }

    private func sendWithSharedTiming(_ action: BotAction, to saved: DeviceRecord, settings: SharedBotSettings,
                                      source: CommandSource, onPossibleWrite: @escaping @MainActor () -> Void,
                                      checkAccess: @escaping @MainActor () throws -> Void) async throws -> CommandAttempt {
        let reservation: SharedBotLease
        do {
            try Task.checkCancellation()
            reservation = try await coordination.claim(settings)
        } catch {
            let message = Task.isCancelled ? TransportFault.cancelled.localizedDescription : error.localizedDescription
            return try recordNotSent(action, to: saved.id, source: source, message: message)
        }

        var possibleWrite = false
        let outcome: Result<CommandAttempt, any Error>
        do {
            outcome = .success(try await sendSequence(
                action, to: saved, source: source, recentSharedActivity: reservation.recentActivity,
                onPossibleWrite: {
                    possibleWrite = true
                    onPossibleWrite()
                },
                checkAccess: {
                    try checkAccess()
                    try reservation.requireCurrent()
                }
            ))
        } catch {
            outcome = .failure(error)
        }

        // Only an acknowledged ON or OFF counts. A wake tap or a failed attempt carries no direction.
        var direction: BotDirection?
        if possibleWrite, case .success(let attempt) = outcome, attempt.outcome == .acknowledged,
           attempt.purpose != .wake {
            direction = attempt.action.direction
        }
        // Remember the request first, so a finish the server received but we never heard back about
        // is still recognised as this phone's own confirmation.
        if direction != nil {
            try? store.setSharedConfirmationRequestID(saved.id, requestID: reservation.requestID)
        }
        let notice: String?
        do {
            try await coordination.finish(settings, lease: reservation, possibleWrite: possibleWrite,
                                          direction: direction)
            notice = nil
        } catch {
            notice = "The server did not confirm release of the shared timing reservation. It will expire."
        }
        try? store.setSharedTimingNotice(saved.id, message: notice)
        return try outcome.get()
    }

    private func sendSequence(_ action: BotAction, to saved: DeviceRecord, source: CommandSource,
                              recentSharedActivity: Bool, onPossibleWrite: @escaping @MainActor () -> Void,
                              checkAccess: @escaping @MainActor () throws -> Void) async throws -> CommandAttempt {
        let id = saved.id
        if !recentSharedActivity, let wakeAction = saved.wakeAction(for: action, at: Date()) {
            let wake = try await sendOne(wakeAction, to: id, source: source, purpose: .wake,
                                         onPossibleWrite: onPossibleWrite, checkAccess: checkAccess)
            guard wake.outcome == .acknowledged else {
                return try recordNotSent(action, to: id, source: source,
                                         message: "Wake tap: \(wake.outcome.title). \(wake.message ?? "")")
            }
            do {
                try await Task.sleep(for: wakePause ?? .seconds(saved.wakeDelay))
            } catch {
                return try recordNotSent(action, to: id, source: source,
                                         message: "Cancelled after the wake tap.")
            }
        }
        return try await sendOne(action, to: id, source: source,
                                 onPossibleWrite: onPossibleWrite, checkAccess: checkAccess)
    }

    private func recordNotSent(_ action: BotAction, to id: UUID, source: CommandSource,
                               message: String) throws -> CommandAttempt {
        let (_, attempt) = try store.begin(id, action: action, source: source)
        return try finish(attempt, for: id, reply: nil, report: TransportReport(), errorMessage: message)
    }

    private func sendOne(_ action: BotAction, to id: UUID, source: CommandSource,
                         purpose: AttemptPurpose? = nil,
                         onPossibleWrite: @escaping @MainActor () -> Void,
                         checkAccess: @escaping @MainActor () throws -> Void) async throws -> CommandAttempt {
        let (device, attempt) = try store.begin(id, action: action, source: source, purpose: purpose)
        NotificationCenter.default.post(name: DeviceStore.didChange, object: nil)
        var report: TransportReport
        do {
            try Task.checkCancellation()
            try checkAccess()
            guard !device.requiresAuthentication else { throw TransportFault.authentication }
            report = await transport.run(peripheralID: device.peripheralID, action: action) { [store] in
                try checkAccess()
                try store.markPossibleWrite(id, attemptID: attempt.id)
                onPossibleWrite()
            }
        } catch {
            report = TransportReport(fault: error)
        }

        var reply: BotReply?
        var failure = report.fault
        if failure == nil {
            if let packet = report.packet {
                do {
                    reply = try BotProtocol.decode(packet, for: action)
                } catch {
                    failure = TransportFault.malformed
                }
            } else {
                failure = TransportFault.missingReply
            }
        }

        return try finish(attempt, for: id, reply: reply, report: report, errorMessage: failure?.localizedDescription)
    }

    private func finish(_ attempt: CommandAttempt, for id: UUID, reply: BotReply?,
                        report: TransportReport, errorMessage: String?) throws -> CommandAttempt {
        do {
            return try store.finish(id, attemptID: attempt.id, reply: reply, packet: report.packet,
                                    timing: report.timing, errorMessage: errorMessage,
                                    responseDate: reply == nil ? nil : report.responseDate)
        } catch {
            throw StoreError.saveResult
        }
    }

    private func claim() throws -> FileLease {
        guard !isBusy else { throw StoreError.busy }
        let lease = try store.acquireOperation()
        try store.recoverInterrupted()
        isBusy = true
        return lease
    }

    private func release(_ lease: FileLease) {
        withExtendedLifetime(lease) {}
        isBusy = false
        NotificationCenter.default.post(name: DeviceStore.didChange, object: nil)
    }
}
