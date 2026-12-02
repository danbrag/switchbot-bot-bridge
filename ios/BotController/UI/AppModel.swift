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
    private var toastTimer: Task<Void, Never>?
    private let sharing: any SharedTimingService
    /// False in simulation: setup and Bot tokens stay in memory instead of the Keychain.
    private let persistSetup: Bool
    private var memoryTokens: [UUID: String] = [:]
    private let sharedState: any SharedBotStateManaging
    private var isForeground = false
    /// One running watch per shared Bot, remembered with the settings it was started for.
    private var watches: [UUID: (settings: SharedBotSettings, task: Task<Void, Never>)] = [:]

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
    /// A short confirmation shown over the home screen after an action finishes.
    private(set) var toast: String?

    init(store: DeviceStore?, coordinator: CommandCoordinator?, discovery: any BotDiscovery,
         simulated: Bool = false, storageIssue: String? = nil,
         sharing: any SharedTimingService = SharedBotAPI(), persistSetup: Bool = true,
         sharedState: any SharedBotStateManaging = SharedBotAPI()) {
        self.sharing = sharing
        self.sharedState = sharedState
        self.persistSetup = persistSetup
        self.store = store
        self.coordinator = coordinator
        self.discovery = discovery
        self.simulated = simulated
        self.storageIssue = storageIssue
        if persistSetup, let store {
            // Move tokens saved by older builds into the App Group so the widget can read them.
            let accounts = ((try? store.devices()) ?? []).compactMap { $0.sharedBot?.credentialID.uuidString }
            SharedBotCredentials.migrateToGroup(accounts: accounts + ["server-setup"])
        }
        serverSetup = persistSetup ? ServerSetup.saved() : nil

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
        syncWatches()
    }

    // MARK: Live shared state

    /// Fetches shared state once and then watches it while the app is in the foreground.
    func setForeground(_ active: Bool) {
        guard active != isForeground else { return }
        isForeground = active
        if active { refresh() } else { stopWatches() }
    }

    private func stopWatches() {
        for entry in watches.values { entry.task.cancel() }
        watches = [:]
    }

    /// Starts, stops, or restarts watches so they match the shared Bots currently saved.
    private func syncWatches() {
        guard isForeground, store != nil else { return }
        let wanted = Dictionary(uniqueKeysWithValues: devices.compactMap { device in
            device.sharedBot.map { (device.id, $0) }
        })
        for (id, entry) in watches where wanted[id] != entry.settings {
            entry.task.cancel()
            watches[id] = nil
        }
        for (id, settings) in wanted where watches[id] == nil {
            watches[id] = (settings, Task { [weak self] in await self?.watch(id, settings) })
        }
    }

    private func watch(_ id: UUID, _ settings: SharedBotSettings) async {
        if let status = try? await sharedState.status(settings) { record(status, id, settings) }
        guard !Task.isCancelled else { return }
        await SharedStatusWatcher(settings: settings, api: sharedState) { [weak self] status in
            self?.record(status, id, settings)
        }.run()
    }

    /// Saves a server reply. This only touches stored state, never the Bot.
    private func record(_ status: SharedBotStatus, _ id: UUID, _ settings: SharedBotSettings) {
        guard let store, (try? store.recordSharedStatus(id, status: status, shared: settings)) != nil else { return }
        refresh()
    }

    /// Pull-to-refresh: reads every shared Bot's state now.
    func refreshAllShared() async {
        let targets = devices.compactMap { device in device.sharedBot.map { (device.id, $0) } }
        guard !targets.isEmpty else { return }
        // Unstructured, so the list re-rendering mid-refresh cannot cancel the requests.
        await Task {
            await withTaskGroup(of: Void.self) { group in
                for (id, settings) in targets {
                    group.addTask { [sharedState] in
                        guard let status = try? await sharedState.status(settings) else { return }
                        await self.record(status, id, settings)
                    }
                }
            }
        }.value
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

    func confirm(_ message: String) {
        toast = message
        toastTimer?.cancel()
        toastTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            self?.toast = nil
        }
    }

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
        let token = try readToken(settings.credentialID)
        return try BotEnrollment(server: settings.server.absoluteString, id: settings.sharedID, token: token).code()
    }

    private func readToken(_ id: UUID) throws -> String {
        if persistSetup { return try SharedBotCredentials.read(id) }
        guard let token = memoryTokens[id] else { throw SharedBotError.keychain }
        return token
    }

    private func saveToken(_ token: String, for id: UUID) throws {
        if persistSetup { try SharedBotCredentials.save(token, for: id) } else { memoryTokens[id] = token }
    }

    private func deleteToken(_ id: UUID) {
        if persistSetup { SharedBotCredentials.delete(id) } else { memoryTokens[id] = nil }
    }

    func enableSharedTiming(_ id: UUID, server: String, sharedID: String, token: String) async throws {
        guard let store else { throw StoreError.unavailable }
        let address = try SharedBotSettings.serverURL(server)
        guard let idOnServer = UUID(uuidString: sharedID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw SharedBotError.invalidID
        }
        let settings = SharedBotSettings(server: address, sharedID: idOnServer, credentialID: UUID())
        let accessToken = try SharedBotSettings.accessToken(token)
        try await sharing.verify(settings, token: accessToken)
        try Task.checkCancellation()
        try saveToken(accessToken, for: settings.credentialID)
        do {
            if let previous = try store.configureSharedBot(id, settings: settings) {
                deleteToken(previous.credentialID)
            }
        } catch {
            deleteToken(settings.credentialID)
            throw error
        }
        try? await coordinator?.refreshManualState(for: id)
        refresh()
    }

    func saveServerSetup(_ code: String) async throws {
        let setup = try ServerSetup.decode(code)
        try await sharing.checkSetup(setup)
        try Task.checkCancellation()
        if persistSetup { try setup.save() }
        serverSetup = setup
    }

    func signIn(server: String, password: String) async throws {
        let address = try SharedBotSettings.serverURL(server)
        let setup = try await sharing.signIn(server: address, password: password)
        try Task.checkCancellation()
        if persistSetup { try setup.save() }
        serverSetup = setup
    }

    func removeServerSetup() {
        if persistSetup { ServerSetup.remove() }
        serverSetup = nil
    }

    /// Creates a shared record for this Bot and links it. Returns the code to send to the other iPhone.
    func createSharedRecord(for id: UUID) async throws -> String {
        guard let serverSetup else { throw SharedBotError.invalidSetup }
        let enrollment = try await sharing.createSharedBot(serverSetup)
        try await enableSharedTiming(id, server: enrollment.server, sharedID: enrollment.id.uuidString,
                                     token: enrollment.token)
        return try enrollment.code()
    }

    func disableSharedTiming(_ id: UUID) throws {
        guard let store else { throw StoreError.unavailable }
        if let previous = try store.configureSharedBot(id, settings: nil) {
            deleteToken(previous.credentialID)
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
