import Foundation
import Observation

@MainActor
@Observable
final class AppModel {
    struct Work {
        let device: UUID?
        let label: String
    }

    private let store: DeviceStore?
    private let coordinator: CommandCoordinator?
    private let discovery: any BotDiscovery
    private var scanTimer: Task<Void, Never>?
    private var operation: Task<Void, Never>?

    let simulated: Bool
    private(set) var devices: [DeviceRecord] = []
    private(set) var nearby: [NearbyBot] = []
    private(set) var radio: RadioState = .inactive
    private(set) var scanning = false
    private(set) var didScan = false
    private(set) var work: Work?
    private(set) var storageIssue: String?
    /// Lets this iPhone create shared Bot records. Saved in the Keychain, never in device records.
    private(set) var serverSetup: ServerSetup?
    var errorMessage: String?

    init(store: DeviceStore?, coordinator: CommandCoordinator?, discovery: any BotDiscovery,
         simulated: Bool = false, storageIssue: String? = nil) {
        self.store = store
        self.coordinator = coordinator
        self.discovery = discovery
        self.simulated = simulated
        self.storageIssue = storageIssue
        serverSetup = simulated ? nil : ServerSetup.saved()

        discovery.onState = { [weak self] state in
            guard let self else { return }
            self.radio = state
            if state != .ready && state != .starting { self.stopScan() }
        }
        discovery.onBot = { [weak self] bot in
            guard let self else { return }
            if let index = self.nearby.firstIndex(where: { $0.id == bot.id }) {
                // Avoid reshuffling rows while choosing a nearby Bot.
                if self.nearby[index] != bot { self.nearby[index] = bot }
            } else {
                self.nearby.append(bot)
            }
        }
        refresh()
        if !devices.isEmpty { discovery.enable() }
    }

    func refresh() {
        guard let store else { return }
        do {
            try store.recoverIfIdle()
            devices = try store.devices()
            storageIssue = nil
        } catch {
            storageIssue = error.localizedDescription
        }
    }

    func scan() {
        guard work == nil else { return }
        stopScan()
        nearby = []
        scanning = true
        didScan = true
        discovery.startScan()
        guard scanning else { return }
        scanTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.stopScan()
        }
    }

    func stopScan() {
        scanTimer?.cancel()
        scanTimer = nil
        scanning = false
        discovery.stopScan()
    }

    func save(_ bot: NearbyBot, labels: DeviceLabels?, replacing id: UUID?, wakeTap: WakeTap? = nil,
              onSuccess: @escaping () -> Void) {
        guard let coordinator, work == nil else { return }
        stopScan()
        work = Work(device: id, label: "Verifying Bot…")
        operation = Task {
            defer { finishWork() }
            do {
                try await coordinator.save(bot, labels: labels, replacing: id, wakeTap: wakeTap)
                onSuccess()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func send(_ action: BotAction, device: UUID) {
        guard let coordinator, work == nil else { return }
        stopScan()
        let wake = devices.first { $0.id == device }?.wakeAction(for: action, at: Date()) != nil
        let label = switch action {
        case .info: "Reading Bot info…"
        case _ where wake: "Waking thermostat, then sending \(action.title)…"
        default: "Sending \(action.title)…"
        }
        work = Work(device: device, label: label)
        operation = Task {
            defer { finishWork() }
            do {
                let result = try await coordinator.send(action, to: device, source: simulated ? .simulation : .app)
                if action == .info && result.outcome != .acknowledged {
                    errorMessage = "\(result.outcome.title). \(result.message ?? "")"
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func cancelOperation() { operation?.cancel() }

    private func finishWork() {
        work = nil
        operation = nil
        refresh()
    }

    func rename(_ id: UUID, labels: DeviceLabels) -> Bool {
        change { try $0.rename(id, labels: labels) }
    }

    func configureWake(_ id: UUID, tap: WakeTap?, delay: Int) {
        _ = change { try $0.configureWake(id, tap: tap, delay: delay) }
    }

    func recordManualState(_ direction: BotDirection, device id: UUID) async throws {
        guard let coordinator else { throw StoreError.unavailable }
        try await coordinator.recordManualState(direction, for: id)
        refresh()
    }

    func refreshManualState(for id: UUID) async throws {
        try await coordinator?.refreshManualState(for: id)
        refresh()
    }

    func enrollmentCode(for settings: SharedBotSettings) throws -> String {
        let token = try SharedBotCredentials.read(settings.credentialID)
        return try BotEnrollment(server: settings.server.absoluteString, id: settings.sharedID, token: token).code()
    }

    func enableSharedTiming(_ id: UUID, server: String, sharedID: String, token: String) async throws {
        guard !simulated, let store else { throw StoreError.unavailable }
        let address = try SharedBotSettings.serverURL(server)
        guard let idOnServer = UUID(uuidString: sharedID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw SharedBotError.invalidID
        }
        let settings = SharedBotSettings(server: address, sharedID: idOnServer, credentialID: UUID())
        let accessToken = try SharedBotSettings.accessToken(token)
        try await SharedBotAPI().verify(settings, token: accessToken)
        try Task.checkCancellation()
        try SharedBotCredentials.save(accessToken, for: settings.credentialID)
        do {
            if let previous = try store.configureSharedBot(id, settings: settings) {
                SharedBotCredentials.delete(previous.credentialID)
            }
        } catch {
            SharedBotCredentials.delete(settings.credentialID)
            throw error
        }
        try? await coordinator?.refreshManualState(for: id)
        refresh()
    }

    func saveServerSetup(_ code: String) async throws {
        guard !simulated else { throw StoreError.unavailable }
        let setup = try ServerSetup.decode(code)
        try await SharedBotAPI().checkSetup(setup)
        try Task.checkCancellation()
        try setup.save()
        serverSetup = setup
    }

    func signIn(server: String, password: String) async throws {
        guard !simulated else { throw StoreError.unavailable }
        let address = try SharedBotSettings.serverURL(server)
        let setup = try await SharedBotAPI().signIn(server: address, password: password)
        try Task.checkCancellation()
        try setup.save()
        serverSetup = setup
    }

    func removeServerSetup() {
        ServerSetup.remove()
        serverSetup = nil
    }

    /// Creates a shared record for this Bot and links it. Returns the code to send to the other iPhone.
    func createSharedRecord(for id: UUID) async throws -> String {
        guard !simulated, let serverSetup else { throw SharedBotError.invalidSetup }
        let enrollment = try await SharedBotAPI().createSharedBot(serverSetup)
        try await enableSharedTiming(id, server: enrollment.server, sharedID: enrollment.id.uuidString,
                                     token: enrollment.token)
        return try enrollment.code()
    }

    func disableSharedTiming(_ id: UUID) throws {
        guard let store else { throw StoreError.unavailable }
        if let previous = try store.configureSharedBot(id, settings: nil) {
            SharedBotCredentials.delete(previous.credentialID)
        }
        refresh()
    }

    func dismissWarning(_ id: UUID, attemptID: UUID) {
        _ = change { try $0.dismissWarning(id, attemptID: attemptID) }
    }

    func remove(_ id: UUID) -> Bool {
        change { try $0.remove(id) }
    }

    private func change(_ update: (DeviceStore) throws -> Void) -> Bool {
        guard let store else { return false }
        do {
            try update(store)
            refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func canSend(_ device: DeviceRecord) -> Bool {
        work == nil && storageIssue == nil && !devices.contains(where: { $0.latestAttempt?.isPending == true })
            && !device.requiresAuthentication
            && device.latestAttempt?.isPending != true && radio == .ready
    }
}
