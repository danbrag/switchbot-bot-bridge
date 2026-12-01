#if DEBUG
import Foundation

@MainActor
final class MockBluetooth: BotTransport, BotDiscovery {
    nonisolated static let infoPacket = Data([0x01, 0x64, 0x42, 0x64, 0x00, 0x00, 0x00, 0x63, 0x00, 0x20, 0x00, 0x00, 0x00])
    nonisolated static let onPacket = Data([0x01, 0x48, 0x80])
    nonisolated static let offPacket = Data([0x01, 0x48, 0x40])
    nonisolated static let pressPacket = Data([0x01, 0xFF, 0x00])

    enum Scenario {
        case normal, beforeWriteTimeout, afterWriteTimeout, disconnectAfterWrite, malformed, rejected, unsupported
    }

    var onState: ((RadioState) -> Void)?
    var onBot: ((NearbyBot) -> Void)?
    var scenario: Scenario = .normal
    var delay: Duration = .milliseconds(300)
    var onWrite: (() -> Void)?
    private(set) var writes: [BotAction] = []
    let candidates = ["Demo Bot", "Desk Bot"].map { name in
        NearbyBot(id: UUID(), name: name, rssi: -55, advertisement: BotAdvertisement(
            serviceData: Data([0x48, 0x00, 0x64]), manufacturerData: Data([0x69, 0x09])
        )!)
    }

    func enable() { onState?(.ready) }

    func startScan() {
        enable()
        candidates.forEach { onBot?($0) }
    }

    func stopScan() {}

    func run(peripheralID: UUID, action: BotAction?,
             beforeWrite: @escaping @MainActor () throws -> Void) async -> TransportReport {
        var timing = CommandTiming()
        do {
            try await Task.sleep(for: delay)
            if scenario == .beforeWriteTimeout { throw TransportFault.timeout("connecting to the Bot") }
            timing.connectionMS = 250
            guard let action else { return TransportReport(timing: timing) }
            try beforeWrite()
            writes.append(action)
            onWrite?()
            try await Task.sleep(for: delay)
            switch scenario {
            case .afterWriteTimeout: throw TransportFault.timeout("waiting for the Bot’s acknowledgment")
            case .disconnectAfterWrite: throw TransportFault.disconnected
            case .malformed: return TransportReport(packet: Data([0x01, 0x64, 0x42, 0x64]), timing: timing)
            case .rejected: return TransportReport(packet: Data([0x09]), timing: timing)
            case .unsupported: return TransportReport(packet: Data([0x05, 0x48, 0xC0]), timing: timing)
            case .normal, .beforeWriteTimeout: break
            }
            let packet = switch action {
            case .on: Self.onPacket
            case .off: Self.offPacket
            case .press: Self.pressPacket
            case .info: Self.infoPacket
            }
            timing.acknowledgmentMS = 62
            return TransportReport(packet: packet, timing: timing)
        } catch {
            return TransportReport(timing: timing, fault: error is CancellationError ? TransportFault.cancelled : error)
        }
    }
}
#endif
