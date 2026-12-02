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
    try requireShortcutAccess()
    let store = try AppServices.live.get()
    guard let coordinator = AppServices.coordinator else { throw StoreError.unavailable }
    guard let current = try store.devices().first(where: { $0.id == id }) else { throw StoreError.missingDevice }
    var possibleWrite = false
    let result = try await coordinator.send(action, to: id, source: .shortcut,
                                            onPossibleWrite: { possibleWrite = true },
                                            checkAccess: requireShortcutAccess)
    guard result.outcome == .acknowledged else {
        var failure = "\(current.labels.name) \(action.title): \(result.outcome.title)."
        if let details = result.message { failure += " \(details)" }
        if result.outcome == .notSent && !possibleWrite {
            failure += " Open Bot Controller to inspect the device card and send the command there if appropriate."
        }
        throw ShortcutFailure.command(failure)
    }
    var message = "\(current.labels.name) acknowledged \(action.title)."
    if let notice = (try? store.devices())?.first(where: { $0.id == id })?.sharedTimingNotice {
        message += " \(notice)"
    }
    return message
}

@MainActor
private func requireShortcutAccess() throws {
    guard UIApplication.shared.isProtectedDataAvailable else {
        throw ShortcutFailure.command("Unlock this iPhone to access Bot Controller’s saved devices.")
    }
}

struct TurnBotOnIntent: AppIntent {
    static let title: LocalizedStringResource = "Turn Bot On"
    static let description: IntentDescription? = "Sends ON to a saved nearby Bot over Bluetooth."
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background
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
    static let description: IntentDescription? = "Sends OFF to a saved nearby Bot over Bluetooth."
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background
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
        try? await AppServices.coordinator?.refreshManualState(for: bot.id)
        guard let current = try store.devices().first(where: { $0.id == bot.id }) else { throw StoreError.missingDevice }
        var message = "This iPhone has no acknowledged ON or OFF command for \(current.labels.name) yet."
        if let acknowledged = current.lastAcknowledged {
            message = "Last acknowledged command on this iPhone for \(current.labels.name): \(acknowledged.direction.title) at \(acknowledged.date.formatted(date: .abbreviated, time: .shortened))."
        }
        if let known = current.lastKnown {
            let time = known.date.formatted(date: .abbreviated, time: .shortened)
            switch known.kind {
            case .manual:
                message = "\(current.labels.name) was manually reported \(known.direction.title) at \(time). " + message
            case .otherDevice:
                message = "\(current.labels.name) was confirmed \(known.direction.title) by another device at \(time). " + message
            case .thisPhone: break
            }
        }
        if let attempt = current.latestAttempt, attempt.isPending {
            message += " \(attempt.title) is in progress."
        }
        if let uncertainty = current.physicalUncertainty {
            message += " \(uncertainty.physicalNotice)."
        }
        return .result(value: message, dialog: "\(message)")
    }
}
