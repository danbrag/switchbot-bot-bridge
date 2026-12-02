import AppIntents
import Foundation

struct SavedBotEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Bot"
    static let defaultQuery = SavedBotQuery()

    let id: UUID
    let name: String
    let room: String

    var displayRepresentation: DisplayRepresentation {
        if room.isEmpty { return DisplayRepresentation(title: "\(name)") }
        return DisplayRepresentation(title: "\(name)", subtitle: "\(room)")
    }

    init(id: UUID, name: String, room: String) {
        self.id = id
        self.name = name
        self.room = room
    }

    init(_ device: DeviceRecord) {
        id = device.id
        name = device.labels.name
        room = device.labels.room
    }
}

/// Reads only the shared store, so it works in both the app and the widget extension.
struct SavedBotQuery: EntityQuery {
    func entities(for identifiers: [SavedBotEntity.ID]) throws -> [SavedBotEntity] {
        let devices = try SharedStore.live.get().devices()
        return identifiers.compactMap { id in devices.first { $0.id == id }.map(SavedBotEntity.init) }
    }

    func suggestedEntities() throws -> [SavedBotEntity] {
        try SharedStore.live.get().devices().map(SavedBotEntity.init)
    }
}

enum BotCommandDirection: String, AppEnum {
    case on, off

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Direction"
    static let caseDisplayRepresentations: [BotCommandDirection: DisplayRepresentation] = [
        .on: "On", .off: "Off",
    ]

    var action: BotAction { self == .on ? .on : .off }
}

private struct WidgetExecutionError: LocalizedError {
    var errorDescription: String? { "Open Bot Controller to send this command." }
}

/// Used by widget buttons. As a `LiveActivityIntent` compiled into both the app and the extension, the
/// system runs `perform()` in the app process, where Bluetooth, the operation lock, and the shared-server
/// reservation live. The extension build never executes it.
struct BotCommandIntent: AppIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Send Bot Command"
    static let description: IntentDescription? = "Sends ON or OFF to a saved nearby Bot over Bluetooth."
    static let isDiscoverable = false
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Parameter(title: "Bot") var bot: SavedBotEntity
    @Parameter(title: "Direction") var direction: BotCommandDirection

    init() {}

    init(bot: SavedBotEntity, direction: BotCommandDirection) {
        self.bot = bot
        self.direction = direction
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Widget buttons never reach the extension's copy; see the type comment.
        #if BOT_WIDGET_EXTENSION
        if true { throw WidgetExecutionError() }
        return .result()
        #else
        _ = try await runAction(direction.action, id: bot.id, source: .widget)
        return .result()
        #endif
    }
}
