import Darwin
import Foundation
#if !BOT_WIDGET_EXTENSION
import WidgetKit
#endif

enum StoreError: LocalizedError {
    case busy, missingDevice, duplicateDevice, duplicateSharedBot, emptyName, invalidAttempt, unavailable, io, historyBusy, saveResult

    var errorDescription: String? {
        switch self {
        case .busy: "Another Bluetooth operation is in progress."
        case .missingDevice: "This Bot is no longer saved."
        case .duplicateDevice: "This Bot is already saved."
        case .duplicateSharedBot: "This shared Bot ID is already linked to another Bot on this iPhone."
        case .emptyName: "Enter a name for this Bot."
        case .invalidAttempt: "The command could not be safely recorded."
        case .unavailable: "Local storage is unavailable. Check the App Group signing configuration."
        case .historyBusy: "Local history is busy. Try again in a moment."
        case .saveResult: "The command result couldn’t be saved. Check the physical device before trying again."
        case .io: "Bot Controller could not access its local history."
        }
    }
}

final class FileLease {
    private let descriptor: Int32

    init?(_ url: URL) throws {
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw StoreError.io }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            let busy = errno == EWOULDBLOCK
            close(fd)
            if busy { return nil }
            throw StoreError.io
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}

struct DeviceStore: Sendable {
    static let didChange = Notification.Name("BotControllerStoreDidChange")

    let directory: URL
    private var stateFile: URL { directory.appending(path: "devices.json") }
    private var operationLock: URL { directory.appending(path: "bluetooth.lock") }
    private var stateLock: URL { directory.appending(path: "devices.lock") }

    static func live() throws -> Self {
        let manager = FileManager.default
        let group = Bundle.main.object(forInfoDictionaryKey: "BotControllerAppGroup") as? String ?? ""
        let appSupport = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "BotController", directoryHint: .isDirectory)
        var legacy: URL?
        let directory: URL
        if group.isEmpty {
            directory = appSupport
        } else if let shared = manager.containerURL(forSecurityApplicationGroupIdentifier: group) {
            directory = shared.appending(path: "BotController", directoryHint: .isDirectory)
            legacy = appSupport
        } else {
            #if targetEnvironment(simulator)
            // Unsigned simulator builds have no group container.
            directory = appSupport
            #else
            throw StoreError.unavailable
            #endif
        }
        try prepareDirectory(directory)
        #if !BOT_WIDGET_EXTENSION
        // The extension's own application support is never the legacy location.
        if let legacy { try migrateLegacyStore(from: legacy, to: directory) }
        #endif
        return Self(directory: directory)
    }

    private static func prepareDirectory(_ url: URL) throws {
        var url = url
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private static func lease(_ url: URL) throws -> FileLease {
        // A peer holds this only for one atomic replacement.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        repeat {
            if let lease = try FileLease(url) { return lease }
            Thread.sleep(forTimeInterval: 0.01)
        } while clock.now < deadline
        throw StoreError.historyBusy
    }

    /// One-time move of the app-private store into the App Group directory. The group file is never
    /// overwritten, the legacy file is kept as `devices.json.migrated`, and a crash at any point either
    /// leaves the legacy file in place or leaves a complete group file that makes the next run a no-op.
    static func migrateLegacyStore(from legacy: URL, to group: URL) throws {
        let manager = FileManager.default
        let legacyFile = legacy.appending(path: "devices.json")
        let groupFile = group.appending(path: "devices.json")
        guard !manager.fileExists(atPath: groupFile.path), manager.fileExists(atPath: legacyFile.path) else { return }
        try prepareDirectory(group)
        let legacyLease = try lease(legacy.appending(path: "devices.lock"))
        let groupLease = try lease(group.appending(path: "devices.lock"))
        defer { withExtendedLifetime((legacyLease, groupLease)) {} }
        // Re-check now that both locks are held.
        guard !manager.fileExists(atPath: groupFile.path), manager.fileExists(atPath: legacyFile.path) else { return }

        let temporary = group.appending(path: ".devices.json.migrating-\(UUID().uuidString)")
        try Data(contentsOf: legacyFile).write(
            to: temporary, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { try? manager.removeItem(at: temporary) }
        // link(2) fails with EEXIST instead of replacing a file that appeared meanwhile.
        guard link(temporary.path, groupFile.path) == 0 else {
            if errno == EEXIST { return }
            throw StoreError.io
        }
        var backup = legacy.appending(path: "devices.json.migrated")
        if manager.fileExists(atPath: backup.path) {
            backup = legacy.appending(path: "devices.json.migrated-\(UUID().uuidString)")
        }
        try manager.moveItem(at: legacyFile, to: backup)
    }

    func acquireOperation() throws -> FileLease {
        guard let lease = try FileLease(operationLock) else { throw StoreError.busy }
        return lease
    }

    func recoverIfIdle() throws {
        guard let lease = try FileLease(operationLock) else { return }
        defer { withExtendedLifetime(lease) {} }
        try recoverInterrupted()
    }

    // Caller must own the operation lease. Loss of the process releases that lease.
    func recoverInterrupted() throws {
        try transaction { devices in
            for index in devices.indices {
                guard var attempt = devices[index].latestAttempt, attempt.isPending else { continue }
                let possiblySent = attempt.outcome == .possiblySent
                attempt.outcome = possiblySent ? .unknown : .notSent
                attempt.finishedAt = Date()
                attempt.message = possiblySent
                    ? "The previous session ended before the Bot’s reply could be saved."
                    : "The previous session ended before the command was sent."
                devices[index].complete(attempt, info: nil)
            }
        }
    }

    func devices() throws -> [DeviceRecord] { try transaction { $0 } }

    func add(peripheralID: UUID, labels: DeviceLabels, protected: Bool, wakeTap: WakeTap? = nil) throws {
        try save(peripheralID: peripheralID, labels: labels, protected: protected, replacing: nil,
                 wakeTap: wakeTap)
    }

    func relink(_ id: UUID, peripheralID: UUID, protected: Bool) throws {
        try save(peripheralID: peripheralID, labels: nil, protected: protected, replacing: id, wakeTap: nil)
    }

    private func save(peripheralID: UUID, labels: DeviceLabels?, protected: Bool, replacing id: UUID?,
                      wakeTap: WakeTap?) throws {
        try transaction { devices in
            guard !devices.contains(where: { $0.peripheralID == peripheralID && $0.id != id }) else {
                throw StoreError.duplicateDevice
            }
            if let id {
                let index = try index(of: id, in: devices)
                guard devices[index].latestAttempt?.isPending != true else { throw StoreError.busy }
                devices[index].peripheralID = peripheralID
                devices[index].requiresAuthentication = protected
            } else {
                guard let labels = labels?.trimmed, !labels.name.isEmpty else { throw StoreError.emptyName }
                devices.append(DeviceRecord(id: UUID(), peripheralID: peripheralID, labels: labels,
                                            requiresAuthentication: protected, wakeTap: wakeTap))
            }
        }
    }

    func rename(_ id: UUID, labels: DeviceLabels) throws {
        let labels = labels.trimmed
        guard !labels.name.isEmpty else { throw StoreError.emptyName }
        try transaction { devices in
            let index = try index(of: id, in: devices)
            devices[index].labels = labels
        }
    }

    func configureWake(_ id: UUID, tap: WakeTap?, delay: Int) throws {
        let lease = try acquireOperation()
        defer { withExtendedLifetime(lease) {} }
        try recoverInterrupted()
        try transaction { devices in
            let index = try index(of: id, in: devices)
            devices[index].wakeTap = tap
            devices[index].configuredWakeDelay = delay
        }
    }

    func dismissWarning(_ id: UUID, attemptID: UUID) throws {
        try transaction { devices in
            let index = try index(of: id, in: devices)
            let device = devices[index]
            let current = Set([device.latestAttempt?.id, device.physicalUncertainty?.id].compactMap { $0 })
            guard current.contains(attemptID) else { return }
            var dismissed = (device.dismissedWarningIDs ?? []).intersection(current)
            dismissed.insert(attemptID)
            devices[index].dismissedWarningIDs = dismissed
        }
    }

    func configureSharedBot(_ id: UUID, settings: SharedBotSettings?) throws -> SharedBotSettings? {
        let lease = try acquireOperation()
        defer { withExtendedLifetime(lease) {} }
        try recoverInterrupted()
        return try transaction { devices in
            let index = try index(of: id, in: devices)
            if let settings, devices.contains(where: {
                $0.id != id && $0.sharedBot?.sharedID == settings.sharedID
            }) {
                throw StoreError.duplicateSharedBot
            }
            let previous = devices[index].sharedBot
            if previous?.sharedID != settings?.sharedID || previous?.server != settings?.server {
                devices[index].sharedManualState = nil
                devices[index].sharedConfirmation = nil
                devices[index].bridgeSeenAt = nil
                devices[index].lastSharedConfirmationRequestID = nil
            }
            devices[index].sharedBot = settings
            devices[index].sharedTimingNotice = nil
            return previous
        }
    }

    func recordManualState(_ id: UUID, state: ManualBotState, shared settings: SharedBotSettings?) throws {
        try transaction { devices in
            let index = try index(of: id, in: devices)
            guard devices[index].sharedBot == settings else { return }
            if settings == nil {
                devices[index].manualState = state
            } else if state.date >= (devices[index].sharedManualState?.date ?? .distantPast) {
                devices[index].sharedManualState = state
            }
        }
    }

    func recordSharedStatus(_ id: UUID, status: SharedBotStatus, shared settings: SharedBotSettings) throws {
        try transaction { devices in
            let index = try index(of: id, in: devices)
            guard devices[index].sharedBot == settings else { return }
            if let state = status.manual, state.date >= (devices[index].sharedManualState?.date ?? .distantPast) {
                devices[index].sharedManualState = state
            }
            if let confirmed = status.confirmed,
               confirmed.date >= (devices[index].sharedConfirmation?.date ?? .distantPast) {
                devices[index].sharedConfirmation = confirmed
            }
            if let seen = status.bridgeSeen { devices[index].bridgeSeenAt = seen }
        }
    }

    func setSharedConfirmationRequestID(_ id: UUID, requestID: UUID) throws {
        try transaction { devices in
            let index = try index(of: id, in: devices)
            devices[index].lastSharedConfirmationRequestID = requestID
        }
    }

    func setSharedTimingNotice(_ id: UUID, message: String?) throws {
        try transaction { devices in
            let index = try index(of: id, in: devices)
            devices[index].sharedTimingNotice = message
        }
    }

    func remove(_ id: UUID) throws {
        let lease = try acquireOperation()
        defer { withExtendedLifetime(lease) {} }
        try recoverInterrupted()
        let removed = try transaction { devices in
            let index = try index(of: id, in: devices)
            return devices.remove(at: index)
        }
        if let sharedBot = removed.sharedBot {
            SharedBotCredentials.delete(sharedBot.credentialID)
        }
    }

    func begin(_ id: UUID, action: BotAction, source: CommandSource,
               purpose: AttemptPurpose? = nil) throws -> (DeviceRecord, CommandAttempt) {
        try transaction { devices in
            let index = try index(of: id, in: devices)
            guard devices[index].latestAttempt?.isPending != true else { throw StoreError.busy }
            let attempt = CommandAttempt(id: UUID(), action: action, source: source, startedAt: Date(),
                                         outcome: .preparing, purpose: purpose)
            devices[index].latestAttempt = attempt
            return (devices[index], attempt)
        }
    }

    func markPossibleWrite(_ id: UUID, attemptID: UUID, date: Date = Date()) throws {
        try transaction { devices in
            let index = try index(of: id, in: devices)
            guard var attempt = devices[index].latestAttempt,
                  attempt.id == attemptID, attempt.outcome == .preparing else { throw StoreError.invalidAttempt }
            attempt.outcome = .possiblySent
            devices[index].latestAttempt = attempt
            if attempt.action != .info { devices[index].lastActuationWriteAt = date }
        }
    }

    func finish(_ id: UUID, attemptID: UUID, reply: BotReply?, packet: Data?,
                timing: CommandTiming?, errorMessage: String?, responseDate: Date? = nil) throws -> CommandAttempt {
        try transaction { devices in
            let index = try index(of: id, in: devices)
            guard var attempt = devices[index].latestAttempt, attempt.id == attemptID, attempt.isPending else {
                throw StoreError.invalidAttempt
            }
            attempt.finishedAt = responseDate ?? Date()
            attempt.rawReply = packet
            attempt.timing = timing
            attempt.message = errorMessage
            var snapshot: BotInfo?
            switch reply {
            case let .acknowledged(info):
                guard attempt.outcome == .possiblySent else { throw StoreError.invalidAttempt }
                attempt.outcome = .acknowledged
                snapshot = info
            case let .rejected(status):
                guard attempt.outcome == .possiblySent else { throw StoreError.invalidAttempt }
                attempt.outcome = .rejected
                attempt.message = BotProtocol.rejectionMessage(status)
                if status == 0x07 || status == 0x09 || status == 0x0A {
                    devices[index].requiresAuthentication = true
                }
            case nil:
                attempt.outcome = attempt.outcome == .possiblySent ? .unknown : .notSent
            }
            devices[index].complete(attempt, info: snapshot)
            return attempt
        }
    }

    private func index(of id: UUID, in devices: [DeviceRecord]) throws -> Int {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { throw StoreError.missingDevice }
        return index
    }

    private func acquireState() throws -> FileLease {
        // The peer could be suspended while holding the lock. Wait briefly for a
        // normal atomic replacement and return an error if it does not finish.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(75))
        repeat {
            if let lease = try FileLease(stateLock) { return lease }
            Thread.sleep(forTimeInterval: 0.005)
        } while clock.now < deadline
        throw StoreError.historyBusy
    }

    private func transaction<Result>(_ update: (inout [DeviceRecord]) throws -> Result) throws -> Result {
        let lease = try acquireState()
        defer { withExtendedLifetime(lease) {} }
        let original: [DeviceRecord]
        do {
            original = try JSONDecoder().decode([DeviceRecord].self, from: Data(contentsOf: stateFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            original = []
        }
        var devices = original
        let result = try update(&devices)
        if devices != original {
            let data = try JSONEncoder().encode(devices)
            try data.write(to: stateFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #if !BOT_WIDGET_EXTENSION
            WidgetReloader.schedule()
            #endif
        }
        return result
    }
}

#if !BOT_WIDGET_EXTENSION
/// Coalesces bursts of store writes into one widget timeline reload.
@MainActor
private enum WidgetReloader {
    private static var pending: Task<Void, Never>?

    nonisolated static func schedule() {
        Task { @MainActor in
            pending?.cancel()
            pending = Task {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }
}
#endif
