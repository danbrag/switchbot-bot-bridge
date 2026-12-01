import AppIntents
import UIKit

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

    init(_ device: DeviceRecord) {
        id = device.id
        name = device.labels.name
        room = device.labels.room
    }
}

struct SavedBotQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [SavedBotEntity.ID]) throws -> [SavedBotEntity] {
        let devices = try AppServices.live.get().devices()
        return identifiers.compactMap { id in devices.first { $0.id == id }.map(SavedBotEntity.init) }
    }

    @MainActor
    func suggestedEntities() throws -> [SavedBotEntity] {
        try AppServices.live.get().devices().map(SavedBotEntity.init)
    }
}

private enum ShortcutFailure: LocalizedError {
    case command(String)

    var errorDescription: String? {
        switch self {
        case let .command(message): message
        }
    }
}

@MainActor
private func runAction(_ action: BotAction, id: UUID) async throws -> String {
    #if DEBUG
    if ProcessInfo.processInfo.arguments.contains("--simulate") { throw TransportFault.openApp }
    #endif
    guard let coordinator = AppServices.coordinator else { throw StoreError.unavailable }
    // The scene may still be coming forward after a cold start. Before writing,
    // require a foreground app again, including after any connection delay.
    for _ in 0..<20 where UIApplication.shared.applicationState != .active {
        try await Task.sleep(for: .milliseconds(100))
    }
    try requireForeground()
    let store = try AppServices.live.get()
    guard let current = try store.devices().first(where: { $0.id == id }) else { throw StoreError.missingDevice }
    let result = try await coordinator.send(action, to: id, source: .shortcut, checkAccess: requireForeground)
    guard result.outcome == .acknowledged else {
        throw ShortcutFailure.command("\(current.labels.name): \(result.outcome.title). \(result.message ?? "")")
    }
    return "\(current.labels.name) acknowledged \(action.title)."
}

@MainActor
private func requireForeground() throws {
    guard UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
        throw TransportFault.openApp
    }
}

struct TurnBotOnIntent: AppIntent {
    static let title: LocalizedStringResource = "Turn Bot On"
    static let description: IntentDescription? = "Opens Bot Controller and sends ON to a saved nearby Bot."
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .foreground(.immediate)
    @available(iOS 27.0, *)
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Parameter(title: "Bot") var bot: SavedBotEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Turn \(\.$bot) on")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = try await runAction(.on, id: bot.id)
        return .result(dialog: "\(message)")
    }
}

struct TurnBotOffIntent: AppIntent {
    static let title: LocalizedStringResource = "Turn Bot Off"
    static let description: IntentDescription? = "Opens Bot Controller and sends OFF to a saved nearby Bot."
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .foreground(.immediate)
    @available(iOS 27.0, *)
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Parameter(title: "Bot") var bot: SavedBotEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Turn \(\.$bot) off")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = try await runAction(.off, id: bot.id)
        return .result(dialog: "\(message)")
    }
}

struct GetLastCommandIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Last Command"
    static let description: IntentDescription? = "Reads the saved last acknowledged ON or OFF and any newer physical uncertainty."
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Parameter(title: "Bot") var bot: SavedBotEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Get last command for \(\.$bot)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let store = try AppServices.live.get()
        try store.recoverIfIdle()
        guard let current = try store.devices().first(where: { $0.id == bot.id }) else { throw StoreError.missingDevice }
        var message = "\(current.labels.name) has no acknowledged ON or OFF command yet."
        if let acknowledged = current.lastAcknowledged {
            message = "Last acknowledged command for \(current.labels.name): \(acknowledged.direction.title) at \(acknowledged.date.formatted(date: .abbreviated, time: .shortened))."
        }
        if let attempt = current.latestAttempt, attempt.isPending {
            message += " \(attempt.action.title) is in progress."
        }
        if let uncertainty = current.latestPhysicalUncertainty {
            message += uncertainty.outcome == .unknown
                ? " \(uncertainty.action.title) outcome unknown."
                : " PRESS may have changed physical state."
        }
        return .result(value: message, dialog: "\(message)")
    }
}
