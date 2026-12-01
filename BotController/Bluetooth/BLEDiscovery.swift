import CoreBluetooth
import Foundation

@MainActor
final class BLEDiscovery: NSObject, BotDiscovery, @preconcurrency CBCentralManagerDelegate {
    var onState: ((RadioState) -> Void)?
    var onBot: ((NearbyBot) -> Void)?
    private var central: CBCentralManager?
    private var wantsScan = false

    func enable() {
        if let central {
            onState?(RadioState(manager: central))
        } else {
            onState?(.starting)
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    func startScan() {
        wantsScan = true
        enable()
        scanIfReady()
    }

    func stopScan() {
        wantsScan = false
        if central?.isScanning == true { central?.stopScan() }
    }

    private func scanIfReady() {
        guard wantsScan, let central, central.state == .poweredOn, !central.isScanning else { return }
        // FD3D is a service-data key. Filtering by listed service UUIDs would miss
        // devices that publish it only in scan response service data.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onState?(RadioState(manager: central))
        scanIfReady()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard wantsScan, let advertisement = Self.advertisement(advertisementData) else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        onBot?(NearbyBot(id: peripheral.identifier, name: name?.isEmpty == false ? name : nil,
                         rssi: RSSI.intValue, advertisement: advertisement))
    }

    static func advertisement(_ values: [String: Any]) -> BotAdvertisement? {
        let data = values[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        let manufacturerData = values[CBAdvertisementDataManufacturerDataKey] as? Data
        let current = BotAdvertisement.currentService
        let legacy = BotAdvertisement.legacyService
        if let format = serviceData(current, in: data) {
            return BotAdvertisement(serviceData: format, manufacturerData: manufacturerData, serviceDataUUID: current)
        }
        return BotAdvertisement(serviceData: serviceData(legacy, in: data),
                                manufacturerData: manufacturerData, serviceDataUUID: legacy)
    }

    private static func serviceData(_ uuid: String, in data: [CBUUID: Data]) -> Data? {
        data[CBUUID(string: uuid)] ?? data[CBUUID(string: "0000\(uuid)-0000-1000-8000-00805F9B34FB")]
    }
}

extension RadioState {
    @MainActor
    init(manager: CBCentralManager) {
        switch CBManager.authorization {
        case .denied: self = .denied; return
        case .restricted: self = .restricted; return
        default: break
        }
        switch manager.state {
        case .unknown: self = .starting
        case .resetting: self = .resetting
        case .unsupported: self = .unsupported
        case .unauthorized: self = .denied
        case .poweredOff: self = .poweredOff
        case .poweredOn: self = .ready
        @unknown default: self = .unsupported
        }
    }
}
