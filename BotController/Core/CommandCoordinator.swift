import Foundation

@MainActor
final class CommandCoordinator {
    private let store: DeviceStore
    private let transport: any BotTransport
    private(set) var isBusy = false

    init(store: DeviceStore, transport: any BotTransport) {
        self.store = store
        self.transport = transport
    }

    func save(_ bot: NearbyBot, labels: DeviceLabels?, replacing id: UUID?) async throws {
        let lease = try claim()
        defer { release(lease) }
        let report = await transport.run(peripheralID: bot.id, action: nil, beforeWrite: {})
        if let fault = report.fault { throw fault }
        try Task.checkCancellation()
        if let id {
            try store.relink(id, peripheralID: bot.id, protected: bot.advertisement.requiresAuthentication)
        } else if let labels {
            try store.add(peripheralID: bot.id, labels: labels, protected: bot.advertisement.requiresAuthentication)
        } else {
            throw StoreError.emptyName
        }
    }

    func send(_ action: BotAction, to id: UUID, source: CommandSource,
              checkAccess: @escaping @MainActor () throws -> Void = {}) async throws -> CommandAttempt {
        let lease = try claim()
        defer { release(lease) }
        let (device, attempt) = try store.begin(id, action: action, source: source)
        NotificationCenter.default.post(name: DeviceStore.didChange, object: nil)
        var report: TransportReport
        do {
            try Task.checkCancellation()
            try checkAccess()
            guard !device.requiresAuthentication else { throw TransportFault.authentication }
            report = await transport.run(peripheralID: device.peripheralID, action: action) { [store] in
                try checkAccess()
                try store.markPossibleWrite(id, attemptID: attempt.id)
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

        do {
            return try store.finish(id, attemptID: attempt.id, reply: reply, packet: report.packet,
                                    timing: report.timing, errorMessage: failure?.localizedDescription,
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
