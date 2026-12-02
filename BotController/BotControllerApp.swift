import SwiftUI

@MainActor
enum AppServices {
    static let live: Result<DeviceStore, any Error> = SharedStore.live
    static let coordinator: CommandCoordinator? = (try? live.get()).map {
        CommandCoordinator(store: $0, transport: BLETransport())
    }

    static func appModel() -> AppModel {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--simulate") {
            return simulatedModel(populated: !ProcessInfo.processInfo.arguments.contains("--empty"))
        }
        #endif
        let discovery = BLEDiscovery()
        switch live {
        case let .success(store):
            return AppModel(store: store, coordinator: coordinator, discovery: discovery)
        case let .failure(error):
            return AppModel(store: nil, coordinator: nil, discovery: discovery, storageIssue: error.localizedDescription)
        }
    }

    #if DEBUG
    static func simulatedModel(populated: Bool) -> AppModel {
        let transport = MockBluetooth()
        let server = MockSharedServer()
        do {
            let root = FileManager.default.temporaryDirectory.appending(path: "BotSimulation-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let store = DeviceStore(directory: root)
            if populated, let bot = transport.candidates.first {
                try store.add(peripheralID: bot.id,
                              labels: DeviceLabels(name: "Window shade", room: "Living room",
                                                   onLabel: "Double press", offLabel: "Single press"), protected: false)
                if let device = try store.devices().first {
                    let (_, on) = try store.begin(device.id, action: .on, source: .simulation)
                    try store.markPossibleWrite(device.id, attemptID: on.id)
                    _ = try store.finish(device.id, attemptID: on.id, reply: .acknowledged(nil),
                                         packet: MockBluetooth.onPacket,
                                         timing: CommandTiming(connectionMS: 250, acknowledgmentMS: 62), errorMessage: nil)
                    let (_, info) = try store.begin(device.id, action: .info, source: .simulation)
                    try store.markPossibleWrite(device.id, attemptID: info.id)
                    let reply = try BotProtocol.decode(MockBluetooth.infoPacket, for: .info)
                    _ = try store.finish(device.id, attemptID: info.id, reply: reply, packet: MockBluetooth.infoPacket,
                                         timing: CommandTiming(connectionMS: 250, acknowledgmentMS: 62), errorMessage: nil)
                }
            }
            return AppModel(store: store,
                            coordinator: CommandCoordinator(store: store, transport: transport,
                                                            coordination: server, sharedState: server),
                            discovery: transport, simulated: true, sharing: server, persistSetup: false,
                            sharedState: server)
        } catch {
            return AppModel(store: nil, coordinator: nil, discovery: transport, simulated: true,
                            storageIssue: error.localizedDescription, sharing: server, persistSetup: false,
                            sharedState: server)
        }
    }
    #endif
}

@main
struct BotControllerApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var model = AppServices.appModel()

    var body: some Scene {
        WindowGroup {
            DevicesView(model: model)
                .onReceive(NotificationCenter.default.publisher(for: DeviceStore.didChange)) { _ in model.refresh() }
                .onChange(of: phase, initial: true) { _, newPhase in
                    model.setForeground(newPhase == .active)
                    if newPhase == .active { model.refresh() }
                    if newPhase == .background { model.stopScan() }
                }
        }
    }
}
