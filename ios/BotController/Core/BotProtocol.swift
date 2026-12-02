import Foundation

enum BotAction: String, Codable, Sendable, CaseIterable {
    case on, off, press, info

    var title: String {
        switch self {
        case .on: "ON"
        case .off: "OFF"
        case .press: "PRESS"
        case .info: "Refresh info"
        }
    }

    var payload: Data {
        switch self {
        case .on: Data([0x57, 0x01, 0x01])
        case .off: Data([0x57, 0x01, 0x02])
        case .press: Data([0x57, 0x01, 0x00])
        case .info: Data([0x57, 0x02])
        }
    }

    var direction: BotDirection? {
        switch self {
        case .on: .on
        case .off: .off
        case .press, .info: nil
        }
    }
}

enum BotDirection: String, Codable, Sendable {
    case on, off

    var title: String { rawValue.uppercased() }
}

struct BotInfo: Codable, Equatable, Sendable {
    let battery: Int
    let firmwareTenths: Int
    let motorStrength: Int
    let rawMode: UInt8

    var firmware: String { "\(firmwareTenths / 10).\(firmwareTenths % 10)" }
}

enum BotReply: Equatable, Sendable {
    case acknowledged(BotInfo?)
    case rejected(UInt8)
}

enum BotProtocolError: Error { case malformed }

enum BotProtocol {
    static let service = "CBA20D00-224D-11E6-9FB8-0002A5D5C51B"
    static let write = "CBA20002-224D-11E6-9FB8-0002A5D5C51B"
    static let notify = "CBA20003-224D-11E6-9FB8-0002A5D5C51B"

    static func decode(_ data: Data, for action: BotAction) throws -> BotReply {
        let bytes = Array(data)
        guard let status = bytes.first, bytes.count <= 20 else { throw BotProtocolError.malformed }
        if status != 0x01 {
            // Errors may be status-only or carry the action reply's short payload.
            guard bytes.count <= 3 else { throw BotProtocolError.malformed }
            return .rejected(status)
        }
        if action == .info {
            guard bytes.count >= 10, bytes[1] <= 100, bytes[3] <= 100 else {
                throw BotProtocolError.malformed
            }
            return .acknowledged(BotInfo(battery: Int(bytes[1]), firmwareTenths: Int(bytes[2]),
                                         motorStrength: Int(bytes[3]), rawMode: bytes[9]))
        }
        // The vendor documents one running-information byte. Newer examples include two.
        guard (2...3).contains(bytes.count) else { throw BotProtocolError.malformed }
        return .acknowledged(nil)
    }

    static func rejectionMessage(_ status: UInt8) -> String {
        switch status {
        case 0x03: "The Bot reported it was busy."
        case 0x05: "The Bot reported that this command is unsupported."
        case 0x06: "The Bot reported low battery."
        case 0x07, 0x09, 0x0A: "This Bot requires authentication. Password-protected Bots are unsupported."
        default: "The Bot rejected the command (status \(status.hexByte))."
        }
    }
}

struct BotAdvertisement: Equatable, Sendable {
    static let currentService = "FD3D"
    static let legacyService = "000D"

    let requiresAuthentication: Bool
    let company: Company
    let serviceDataUUID: String

    enum Company: Equatable, Sendable {
        case switchBot, nordic, unconfirmed

        var title: String {
            switch self {
            case .switchBot: "SwitchBot (0x0969)"
            case .nordic: "Nordic (0x0059)"
            case .unconfirmed: "Unconfirmed"
            }
        }
    }

    init?(serviceData: Data?, manufacturerData: Data?, serviceDataUUID: String = currentService) {
        guard let serviceData else { return nil }
        let bytes = Array(serviceData)
        guard (3...8).contains(bytes.count), bytes[0] & 0x7F == 0x48 else { return nil }
        // CoreBluetooth keys service data by UUID. Manufacturer data often includes
        // the little-endian company ID, but is optional and can vary by callback.
        switch manufacturerData.map({ Array($0.prefix(2)) }) {
        case [0x69, 0x09]: company = .switchBot
        case [0x59, 0x00]: company = .nordic
        default: company = .unconfirmed
        }
        self.serviceDataUUID = serviceDataUUID
        requiresAuthentication = bytes[0] & 0x80 != 0 || bytes[1] & 0x20 != 0
    }
}

extension UInt8 {
    var hexByte: String { String(format: "0x%02X", self) }
}

extension Data {
    var hexBytes: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
}
