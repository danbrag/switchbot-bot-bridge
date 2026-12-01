import Foundation

@MainActor
final class CommandCoordinator {
    private let store: DeviceStore
    private let transport: any BotTransport
    private let wakePause: Duration?
    private(set) var isBusy = false

    init(store: DeviceStore, transport: any BotTransport, wakePause: Duration? = nil) {
        self.store = store
        self.transport = transport
        self.wakePause = wakePause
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

    func send(_ action: BotAction, to id: UUID, source: CommandSource,
              onPossibleWrite: @escaping @MainActor () -> Void = {},
              checkAccess: @escaping @MainActor () throws -> Void = {}) async throws -> CommandAttempt {
        let lease = try claim()
        defer { release(lease) }
        guard let saved = try store.devices().first(where: { $0.id == id }) else { throw StoreError.missingDevice }
        if let wakeAction = saved.wakeAction(for: action, at: Date()) {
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
