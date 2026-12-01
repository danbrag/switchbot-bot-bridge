import Foundation

struct NearbyBot: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String?
    let rssi: Int
    let advertisement: BotAdvertisement

    var displayName: String { name ?? "SwitchBot Bot" }
}

enum RadioState: Equatable {
    case inactive, starting, ready, poweredOff, denied, restricted, unsupported, resetting

    var message: String {
        switch self {
        case .inactive: "Enable Bluetooth to find nearby Bots."
        case .starting: "Waiting for Bluetooth…"
        case .ready: "Bluetooth ready"
        case .poweredOff: "Turn on Bluetooth to connect to your Bots."
        case .denied: "Allow Bluetooth in Settings to connect to your Bots."
        case .restricted: "Bluetooth access is restricted on this iPhone."
        case .unsupported: "Bluetooth LE is unavailable on this device."
        case .resetting: "Bluetooth is restarting."
        }
    }
}

enum TransportFault: LocalizedError {
    case radio(RadioState), timeout(String), cancelled, unreachable, disconnected, incompatible
    case authentication, bluetooth(String), malformed, missingReply, openApp

    var errorDescription: String? {
        switch self {
        case let .radio(state): state.message
        case let .timeout(stage): "Timed out while \(stage)."
        case .cancelled: "The operation was cancelled."
        case .unreachable: "The saved Bot wasn’t found nearby. Move closer or reconnect it from Details."
        case .disconnected: "The Bot disconnected before the operation could finish."
        case .incompatible: "The Bot service or a required Bluetooth characteristic is unavailable."
        case .authentication: "This Bot requires authentication. Password-protected Bots are unsupported."
        case let .bluetooth(stage): "Bluetooth failed while \(stage)."
        case .malformed: "The Bot sent a response that could not be verified."
        case .missingReply: "The Bot did not return an application acknowledgment."
        case .openApp: "Open Bot Controller, unlock this iPhone, and choose the action there."
        }
    }
}

struct TransportReport {
    var packet: Data?
    var timing = CommandTiming()
    var fault: (any Error)?
    var responseDate: Date?
}

@MainActor
protocol BotTransport {
    // A nil action verifies the GATT interface and subscription without writing.
    // For commands, call beforeWrite synchronously immediately before submitting a write.
    func run(peripheralID: UUID, action: BotAction?,
             beforeWrite: @escaping @MainActor () throws -> Void) async -> TransportReport
}

@MainActor
protocol BotDiscovery: AnyObject {
    var onState: ((RadioState) -> Void)? { get set }
    var onBot: ((NearbyBot) -> Void)? { get set }
    func enable()
    func startScan()
    func stopScan()
}
