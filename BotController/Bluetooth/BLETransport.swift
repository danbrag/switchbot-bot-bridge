import CoreBluetooth
import Foundation
import os

@MainActor
final class BLETransport: BotTransport {
    func run(peripheralID: UUID, action: BotAction?,
             beforeWrite: @escaping @MainActor () throws -> Void) async -> TransportReport {
        let connection = BLEOperation(peripheralID: peripheralID, action: action, beforeWrite: beforeWrite)
        return await connection.run()
    }
}

@MainActor
private final class BLEOperation: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private enum Stage: String {
        case radio = "starting Bluetooth"
        case locating = "finding the saved Bot"
        case connecting = "connecting to the Bot"
        case services = "discovering the Bot service"
        case characteristics = "discovering the Bot characteristics"
        case subscribing = "subscribing to Bot notifications"
        case writing = "waiting for the Bot’s acknowledgment"
        case disconnecting = "disconnecting from the Bot"
    }

    private let serviceID = CBUUID(string: BotProtocol.service)
    private let writeID = CBUUID(string: BotProtocol.write)
    private let notifyID = CBUUID(string: BotProtocol.notify)
    private let peripheralID: UUID
    private let action: BotAction?
    private let beforeWrite: @MainActor () throws -> Void
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private let clock = ContinuousClock()
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var notify: CBCharacteristic?
    private var write: CBCharacteristic?
    private var continuation: CheckedContinuation<TransportReport, Never>?
    private var timeout: Task<Void, Never>?
    private var stage: Stage = .radio
    private var connectionStart: ContinuousClock.Instant?
    private var writeStart: ContinuousClock.Instant?
    private var didWrite = false
    private var reply: Data?
    private var responseDate: Date?
    private var mostRecentMalformed: Data?
    private var timing = CommandTiming()
    private var finalReport: TransportReport?

    init(peripheralID: UUID, action: BotAction?, beforeWrite: @escaping @MainActor () throws -> Void) {
        self.peripheralID = peripheralID
        self.action = action
        self.beforeWrite = beforeWrite
    }

    func run() async -> TransportReport {
        let cancellation = cancelled
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                guard !cancellation.withLock({ $0 }) else {
                    finish(.cancelled)
                    return
                }
                enter(.radio, limit: .seconds(5))
                central = CBCentralManager(delegate: self, queue: .main,
                                           options: [CBCentralManagerOptionShowPowerAlertKey: false])
            }
        } onCancel: { [weak self] in
            cancellation.withLock { $0 = true }
            Task { @MainActor in self?.finish(.cancelled) }
        }
    }

    private func enter(_ next: Stage, limit: Duration) {
        timeout?.cancel()
        stage = next
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard let self, self.stage == next else { return }
            switch next {
            case .disconnecting: self.complete()
            case .locating: self.finish(.unreachable)
            case .writing where self.mostRecentMalformed != nil && self.reply == nil:
                self.finish(.malformed)
            default: self.finish(.timeout(next.rawValue))
            }
        }
    }

    private func finish(_ fault: TransportFault? = nil) {
        resolve(fault: fault)
    }

    private func resolve(fault: (any Error)?) {
        guard continuation != nil, finalReport == nil else { return }
        let diagnosticPacket = reply ?? mostRecentMalformed
        finalReport = TransportReport(packet: diagnosticPacket, timing: timing, fault: fault, responseDate: responseDate)
        if central?.isScanning == true { central?.stopScan() }
        guard let central, let peripheral, peripheral.state != .disconnected else {
            complete()
            return
        }
        enter(.disconnecting, limit: .seconds(1))
        central.cancelPeripheralConnection(peripheral)
    }

    private func complete() {
        guard let continuation, let finalReport else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        peripheral?.delegate = nil
        central?.delegate = nil
        peripheral = nil
        central = nil
        continuation.resume(returning: finalReport)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard continuation != nil, finalReport == nil else { return }
        let state = RadioState(manager: central)
        if state == .ready && stage == .radio {
            if let known = central.retrievePeripherals(withIdentifiers: [peripheralID]).first {
                connect(known, using: central)
            } else {
                enter(.locating, limit: .seconds(6))
                central.scanForPeripherals(withServices: nil)
            }
        } else if state != .ready && state != .starting {
            finish(.radio(state))
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard stage == .locating, peripheral.identifier == peripheralID else { return }
        if action != nil, BLEDiscovery.advertisement(advertisementData)?.requiresAuthentication == true {
            finish(.authentication)
            return
        }
        central.stopScan()
        connect(peripheral, using: central)
    }

    private func connect(_ peripheral: CBPeripheral, using central: CBCentralManager) {
        self.peripheral = peripheral
        peripheral.delegate = self
        connectionStart = clock.now
        enter(.connecting, limit: .seconds(8))
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard stage == .connecting, peripheral === self.peripheral else { return }
        timing.connectionMS = connectionStart.map { milliseconds($0.duration(to: clock.now)) }
        enter(.services, limit: .seconds(4))
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        guard peripheral === self.peripheral else { return }
        if stage == .disconnecting { complete(); return }
        if stage == .connecting { finish(.bluetooth(stage.rawValue)) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: (any Error)?) {
        guard peripheral === self.peripheral else { return }
        if stage == .disconnecting { complete(); return }
        finish(.disconnected)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard stage == .services, peripheral === self.peripheral else { return }
        if let error { fail(error); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            finish(.incompatible)
            return
        }
        enter(.characteristics, limit: .seconds(4))
        peripheral.discoverCharacteristics([writeID, notifyID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        guard stage == .characteristics, peripheral === self.peripheral, service.uuid == serviceID else { return }
        if let error { fail(error); return }
        guard let write = service.characteristics?.first(where: { $0.uuid == writeID }),
              write.properties.contains(.write),
              let notify = service.characteristics?.first(where: { $0.uuid == notifyID }),
              notify.properties.contains(.notify) || notify.properties.contains(.indicate) else {
            finish(.incompatible)
            return
        }
        self.write = write
        self.notify = notify
        enter(.subscribing, limit: .seconds(4))
        peripheral.setNotifyValue(true, for: notify)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: (any Error)?) {
        guard stage == .subscribing, peripheral === self.peripheral, characteristic === notify else { return }
        if let error { fail(error); return }
        guard characteristic.isNotifying, let write else { finish(.incompatible); return }
        guard let action else { finish(); return }

        do {
            // The lock body runs synchronously on the main actor. Only its Bool
            // is shared with the cancellation handler.
            try cancelled.withLockUnchecked { stopped in
                guard !stopped else { throw TransportFault.cancelled }
                try beforeWrite()
                enter(.writing, limit: .seconds(4))
                writeStart = clock.now
                peripheral.writeValue(action.payload, for: write, type: .withResponse)
            }
        } catch {
            resolve(fault: error)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard stage == .writing, peripheral === self.peripheral, characteristic === write else { return }
        if let error { fail(error); return }
        didWrite = true
        if reply != nil { finish() }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard peripheral === self.peripheral, characteristic === notify, finalReport == nil else { return }
        guard stage == .writing, reply == nil, let action else {
            timing.ignoredNotifications += 1
            return
        }
        if let error { fail(error); return }
        guard let packet = characteristic.value, (try? BotProtocol.decode(packet, for: action)) != nil else {
            mostRecentMalformed = characteristic.value.map { Data($0.prefix(20)) } ?? Data()
            timing.ignoredNotifications += 1
            return
        }
        reply = packet
        responseDate = Date()
        timing.acknowledgmentMS = writeStart.map { milliseconds($0.duration(to: clock.now)) }
        if didWrite { finish() }
    }

    private func fail(_ error: any Error) {
        let nsError = error as NSError
        let authenticationCodes = [
            CBATTError.Code.insufficientAuthentication.rawValue,
            CBATTError.Code.insufficientEncryption.rawValue,
            CBATTError.Code.insufficientAuthorization.rawValue
        ]
        if nsError.domain == CBATTErrorDomain, authenticationCodes.contains(nsError.code) {
            finish(.authentication)
        } else {
            finish(.bluetooth(stage.rawValue))
        }
    }

    private func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
}
