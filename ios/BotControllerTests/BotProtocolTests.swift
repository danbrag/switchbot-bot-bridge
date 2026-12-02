import CoreBluetooth
import XCTest
@testable import BotController

final class BotProtocolTests: XCTestCase {
    func testPayloads() {
        XCTAssertEqual(BotAction.info.payload, Data([0x57, 0x02]))
        XCTAssertEqual(BotAction.on.payload, Data([0x57, 0x01, 0x01]))
        XCTAssertEqual(BotAction.off.payload, Data([0x57, 0x01, 0x02]))
        XCTAssertEqual(BotAction.press.payload, Data([0x57, 0x01, 0x00]))
    }

    func testInfoFixture() throws {
        let expected = BotInfo(battery: 100, firmwareTenths: 66, motorStrength: 100, rawMode: 0x20)
        XCTAssertEqual(try BotProtocol.decode(MockBluetooth.infoPacket, for: .info), .acknowledged(expected))
        XCTAssertEqual(expected.firmware, "6.6")
        XCTAssertEqual(BotInfo(battery: 14, firmwareTenths: 70, motorStrength: 40, rawMode: 0).firmware, "7.0")
    }

    func testActionFixturesAndExplicitRejection() throws {
        XCTAssertEqual(try BotProtocol.decode(MockBluetooth.onPacket, for: .on), .acknowledged(nil))
        XCTAssertEqual(try BotProtocol.decode(MockBluetooth.offPacket, for: .off), .acknowledged(nil))
        XCTAssertEqual(try BotProtocol.decode(MockBluetooth.pressPacket, for: .press), .acknowledged(nil))
        XCTAssertEqual(try BotProtocol.decode(Data([0x05, 0x48, 0xC0]), for: .off), .rejected(0x05))
        XCTAssertEqual(try BotProtocol.decode(Data([0x09]), for: .info), .rejected(0x09))
        XCTAssertEqual(try BotProtocol.decode(Data([0x89]), for: .on), .rejected(0x89))
    }

    func testEmptyTruncatedOutOfRangeAndMismatchedResponses() {
        for packet in [Data(), Data([0x01]), Data([0x01, 0x48, 0x40, 0x00]), MockBluetooth.infoPacket] {
            XCTAssertThrowsError(try BotProtocol.decode(packet, for: .on))
        }
        let invalidBattery = Data([0x01, 101, 66, 100, 0, 0, 0, 0, 0, 0x20])
        let invalidStrength = Data([0x01, 100, 66, 200, 0, 0, 0, 0, 0, 0x20])
        for packet in [Data(), MockBluetooth.offPacket, invalidBattery, invalidStrength, Data(repeating: 0x01, count: 21)] {
            XCTAssertThrowsError(try BotProtocol.decode(packet, for: .info))
        }
    }

    @MainActor
    func testCoreBluetoothAdvertisementShapesWithoutName() {
        let current: [String: Any] = [
            CBAdvertisementDataServiceDataKey: [CBUUID(string: "FD3D"): Data([0x48, 0x00, 0x64])],
            CBAdvertisementDataManufacturerDataKey: Data([0x69, 0x09, 1, 2, 3, 4, 5, 6])
        ]
        XCTAssertEqual(BLEDiscovery.advertisement(current)?.company, .switchBot)
        var absentCompany = current
        absentCompany.removeValue(forKey: CBAdvertisementDataManufacturerDataKey)
        XCTAssertEqual(BLEDiscovery.advertisement(absentCompany)?.company, .unconfirmed)
        var payloadOnly = current
        payloadOnly[CBAdvertisementDataManufacturerDataKey] = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        XCTAssertEqual(BLEDiscovery.advertisement(payloadOnly)?.company, .unconfirmed)
        let legacy: [String: Any] = [
            CBAdvertisementDataServiceDataKey: [CBUUID(string: "0000000D-0000-1000-8000-00805F9B34FB"): Data([0xC8, 0x00, 0x64])],
            CBAdvertisementDataManufacturerDataKey: Data([0x59, 0x00])
        ]
        XCTAssertEqual(BLEDiscovery.advertisement(legacy)?.company, .nordic)
        XCTAssertEqual(BLEDiscovery.advertisement(legacy)?.requiresAuthentication, true)
        XCTAssertNil(BLEDiscovery.advertisement([CBAdvertisementDataManufacturerDataKey: Data([0x69, 0x09, 0x48])]))
        for bad in [Data([0x48, 0x00]), Data([0x42, 0x48, 0x64]), Data(repeating: 0x48, count: 9)] {
            XCTAssertNil(BotAdvertisement(serviceData: bad, manufacturerData: Data([0x69, 0x09])))
        }
    }
}
