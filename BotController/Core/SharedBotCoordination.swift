import Foundation
import Security

struct SharedBotSettings: Codable, Equatable, Sendable {
    let server: URL
    let sharedID: UUID
    let credentialID: UUID

    static func serverURL(_ value: String) throws -> URL {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // A bare host like "timing.example.com" means HTTPS. An explicit http:// is still rejected below.
        let raw = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard var parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else {
            throw SharedBotError.invalidServer
        }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        while parts.percentEncodedPath.hasSuffix("/") {
            parts.percentEncodedPath.removeLast()
        }
        guard let url = parts.url else { throw SharedBotError.invalidServer }
        return url
    }

    static func accessToken(_ value: String) throws -> String {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard token.count == 64, token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw SharedBotError.invalidToken
        }
        return token
    }
}

/// Text codes are a prefix followed by unpadded base64url JSON, matching the server's command line.
private enum CodeFormat {
    static func encode<T: Encodable>(_ value: T, prefix: String) throws -> String {
        prefix + (try JSONEncoder().encode(value)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode<T: Decodable>(_ type: T.Type, from raw: String, prefix: String) -> T? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.hasPrefix(prefix), input.utf8.count <= 4096 else { return nil }
        var encoded = String(input.dropFirst(prefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

struct BotEnrollment: Codable, Equatable, Sendable {
    private static let prefix = "bot-controller-v1:"

    let server: String
    let id: UUID
    let token: String

    func code() throws -> String {
        try CodeFormat.encode(self, prefix: Self.prefix)
    }

    static func decode(_ raw: String) throws -> Self {
        guard let entry = CodeFormat.decode(Self.self, from: raw, prefix: prefix),
              let server = try? SharedBotSettings.serverURL(entry.server),
              let token = try? SharedBotSettings.accessToken(entry.token) else { throw SharedBotError.invalidEnrollment }
        return Self(server: server.absoluteString, id: entry.id, token: token)
    }
}

/// Lets this iPhone create shared Bot records on the server. Issued once by `setup-code`.
struct ServerSetup: Codable, Equatable, Sendable {
    private static let prefix = "bot-controller-server-v1:"

    let server: URL
    let token: String

    private struct Entry: Codable {
        let server: String
        let token: String
    }

    static func decode(_ raw: String) throws -> Self {
        guard let entry = CodeFormat.decode(Entry.self, from: raw, prefix: prefix),
              let server = try? SharedBotSettings.serverURL(entry.server),
              let token = try? SharedBotSettings.accessToken(entry.token) else { throw SharedBotError.invalidSetup }
        return Self(server: server, token: token)
    }

    private static let account = "server-setup"

    static func saved() -> Self? {
        guard let data = SharedBotCredentials.readData(account: account) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save() throws {
        try SharedBotCredentials.saveData(try JSONEncoder().encode(self), account: Self.account)
    }

    static func remove() {
        SharedBotCredentials.delete(account: account)
    }
}

struct SharedBotLease: Sendable {
    let requestID: UUID
    let recentActivity: Bool
    let deadline: ContinuousClock.Instant

    func requireCurrent() throws {
        guard ContinuousClock.now < deadline - .seconds(1) else { throw SharedBotError.expired }
    }
}

enum SharedBotError: LocalizedError {
    case invalidEnrollment, invalidSetup, setupRejected, wrongPassword, signInLocked, passwordSignInOff, invalidServer,
         invalidID, invalidToken, keychain, rejected, busy, expired, unavailable

    var errorDescription: String? {
        switch self {
        case .invalidEnrollment: "Enter a complete sharing code."
        case .invalidSetup: "Enter a complete server setup code. It starts with bot-controller-server-v1."
        case .setupRejected: "The server rejected this setup code, or in-app Bot creation is turned off on the server."
        case .wrongPassword: "That server password isn’t correct."
        case .signInLocked: "Too many wrong passwords. The server paused sign-in for 15 minutes."
        case .passwordSignInOff: "Password sign-in is turned off on this server. Use a setup code instead."
        case .invalidServer: "Enter an HTTPS address for the sharing server."
        case .invalidID: "Enter the shared Bot ID issued for this physical Bot."
        case .invalidToken: "Enter the 64-character access token issued for this shared Bot."
        case .keychain: "The saved access token is unavailable. Check Sharing in Bot details."
        case .rejected: "The coordination server rejected the access token for this shared Bot."
        case .busy: "Another phone may be using this Bot. Wait for its request to finish."
        case .expired: "The shared command reservation expired before the Bluetooth write."
        case .unavailable: "The shared timing server is unavailable. Check Sharing in Bot details."
        }
    }
}

/// Tokens live in the Keychain. When the app has an App Group, items are stored with that group as their
/// access group so the widget extension can read them. Items saved by older builds sit in the app's private
/// group; they are read as a fallback and moved by `migrateToGroup`.
enum SharedBotCredentials {
    static let appGroup: String = Bundle.main.object(forInfoDictionaryKey: "BotControllerAppGroup") as? String ?? ""

    private static func base(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "BotController.SharedCommandTiming",
            kSecAttrAccount as String: account
        ]
    }

    private static func inGroup(_ account: String, _ group: String) -> [String: Any] {
        var query = base(account)
        query[kSecAttrAccessGroup as String] = group
        return query
    }

    private static func add(_ data: Data, account: String, group: String?) -> OSStatus {
        var request = group.map { inGroup(account, $0) } ?? base(account)
        request[kSecValueData as String] = data
        request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(request as CFDictionary, nil)
    }

    private static func copyData(_ query: [String: Any]) -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess else { return nil }
        return value as? Data
    }

    static func save(_ token: String, for id: UUID) throws {
        try saveData(Data(token.utf8), account: id.uuidString)
    }

    static func read(_ id: UUID) throws -> String {
        guard let data = readData(account: id.uuidString), let token = String(data: data, encoding: .utf8) else {
            throw SharedBotError.keychain
        }
        return token
    }

    static func delete(_ id: UUID) {
        delete(account: id.uuidString)
    }

    /// Replaces any existing item for the account. Writes into the App Group when there is one. If that is
    /// refused (for example an unsigned build without the entitlement), the token is kept in the app's
    /// private group instead, so it is never lost.
    static func saveData(_ data: Data, account: String) throws {
        delete(account: account)
        let group = appGroup
        if !group.isEmpty, add(data, account: account, group: group) == errSecSuccess { return }
        guard add(data, account: account, group: nil) == errSecSuccess else { throw SharedBotError.keychain }
    }

    /// The App Group item first, then an item saved before the group existed.
    static func readData(account: String) -> Data? {
        let group = appGroup
        if !group.isEmpty, let data = copyData(inGroup(account, group)) { return data }
        return copyData(base(account))
    }

    static func delete(account: String) {
        let group = appGroup
        if !group.isEmpty { SecItemDelete(inGroup(account, group) as CFDictionary) }
        // With no access group this matches the item in every group the process can reach.
        SecItemDelete(base(account) as CFDictionary)
    }

    /// Moves items saved by older builds into the App Group, one account at a time. A legacy item is
    /// removed only after the group copy has been read back, so a failure anywhere keeps the token.
    static func migrateToGroup(accounts: [String]) {
        let group = appGroup
        guard !group.isEmpty else { return }
        for account in accounts { migrate(account, group: group) }
    }

    private static func migrate(_ account: String, group: String) {
        var request = base(account)
        request[kSecReturnAttributes as String] = true
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let items = value as? [[String: Any]] else { return }
        // An unqualified query matches every group, so tell the two apart by each item's own group.
        let hasGroupItem = items.contains { ($0[kSecAttrAccessGroup as String] as? String) == group }
        guard let legacy = items.first(where: { ($0[kSecAttrAccessGroup as String] as? String) != group }),
              let legacyGroup = legacy[kSecAttrAccessGroup as String] as? String,
              let data = legacy[kSecValueData as String] as? Data else { return }
        if !hasGroupItem {
            guard add(data, account: account, group: group) == errSecSuccess else { return }
            guard copyData(inGroup(account, group)) == data else { return }
        } else if copyData(inGroup(account, group)) == nil {
            return
        }
        SecItemDelete(inGroup(account, legacyGroup) as CFDictionary)
    }
}

/// An ON or OFF the Bot acknowledged for any phone or the Bot Bridge, as recorded by the server.
struct SharedConfirmation: Codable, Equatable, Sendable {
    let direction: BotDirection
    let date: Date
    let requestID: UUID
}

struct SharedBotStatus: Equatable, Sendable {
    var manual: ManualBotState?
    var confirmed: SharedConfirmation?
    var bridgeSeen: Date?
}

protocol SharedBotCoordinating: Sendable {
    func claim(_ settings: SharedBotSettings) async throws -> SharedBotLease
    func finish(_ settings: SharedBotSettings, lease: SharedBotLease, possibleWrite: Bool,
                direction: BotDirection?) async throws
}

protocol SharedBotStateManaging: Sendable {
    func status(_ settings: SharedBotSettings) async throws -> SharedBotStatus
    /// Long-polls for a change. Returns nil when the server is too old to offer it.
    func watch(_ settings: SharedBotSettings, cursor: String?) async throws -> (status: SharedBotStatus, cursor: String)?
    func recordManualState(_ direction: BotDirection, id: UUID, settings: SharedBotSettings) async throws -> ManualBotState
}

/// Server-level operations used when connecting this iPhone and sharing a Bot.
protocol SharedTimingService: Sendable {
    func signIn(server: URL, password: String) async throws -> ServerSetup
    func checkSetup(_ setup: ServerSetup) async throws
    func createSharedBot(_ setup: ServerSetup) async throws -> BotEnrollment
    func verify(_ settings: SharedBotSettings, token: String) async throws
}

struct SharedBotAPI: SharedBotCoordinating, SharedBotStateManaging, SharedTimingService {
    struct ClaimResponse: Decodable {
        let leaseMilliseconds: Int
        let recentActivity: Bool

        enum CodingKeys: String, CodingKey {
            case leaseMilliseconds = "lease_ms"
            case recentActivity = "recent_activity"
        }
    }

    private struct LeaseRequest: Encodable {
        let requestID: String
        var possibleWrite: Bool?
        var direction: BotDirection?

        enum CodingKeys: String, CodingKey {
            case requestID = "request_id"
            case possibleWrite = "possible_write"
            case direction
        }
    }

    private struct ManualRequest: Encodable {
        let requestID: String
        let direction: BotDirection

        enum CodingKeys: String, CodingKey {
            case requestID = "request_id"
            case direction
        }
    }

    struct ManualResponse: Decodable {
        struct Report: Decodable {
            let id: UUID
            let direction: BotDirection
            let recordedMilliseconds: Int64

            enum CodingKeys: String, CodingKey {
                case id, direction
                case recordedMilliseconds = "recorded_ms"
            }

            var state: ManualBotState {
                ManualBotState(id: id, direction: direction,
                               date: Date(timeIntervalSince1970: Double(recordedMilliseconds) / 1000))
            }
        }

        struct Confirmation: Decodable {
            let direction: BotDirection
            let recordedMilliseconds: Int64
            let requestID: UUID

            enum CodingKeys: String, CodingKey {
                case direction
                case recordedMilliseconds = "recorded_ms"
                case requestID = "request_id"
            }
        }

        let report: Report?
        let confirmation: Confirmation?
        let bridgeSeenMilliseconds: Int64?

        enum CodingKeys: String, CodingKey {
            case report = "manual_state"
            case confirmation = "last_confirmed"
            case bridgeSeenMilliseconds = "bridge_seen_ms"
        }

        /// Servers older than 0.5.0 omit the confirmation and presence fields.
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            report = try container.decodeIfPresent(Report.self, forKey: .report)
            confirmation = try? container.decodeIfPresent(Confirmation.self, forKey: .confirmation)
            bridgeSeenMilliseconds = try? container.decodeIfPresent(Int64.self, forKey: .bridgeSeenMilliseconds)
        }

        var status: SharedBotStatus {
            SharedBotStatus(
                manual: report?.state,
                confirmed: confirmation.map {
                    SharedConfirmation(direction: $0.direction,
                                       date: Date(timeIntervalSince1970: Double($0.recordedMilliseconds) / 1000),
                                       requestID: $0.requestID)
                },
                bridgeSeen: bridgeSeenMilliseconds.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        }
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 4
        settings.timeoutIntervalForResource = 6
        settings.httpShouldSetCookies = false
        return URLSession(configuration: settings, delegate: RejectRedirects(), delegateQueue: nil)
    }()

    /// The server holds a watch for up to 20 seconds, so it gets a longer timeout than other requests.
    private static let watchSession: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 25
        settings.timeoutIntervalForResource = 27
        settings.httpShouldSetCookies = false
        return URLSession(configuration: settings, delegate: RejectRedirects(), delegateQueue: nil)
    }()

    static func isValidCursor(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private struct WatchRequest: Encodable {
        let cursor: String?

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(cursor, forKey: .cursor)   // always present, null on the first call
        }

        enum CodingKeys: String, CodingKey { case cursor }
    }

    private struct CursorField: Decodable {
        let cursor: String
    }

    private struct CreatedRecord: Decodable {
        let id: UUID
        let token: String
    }

    private struct LoginRequest: Encodable {
        let password: String
    }

    private struct LoginResponse: Decodable {
        let token: String
    }

    /// Exchanges the server password for the setup token that lets this iPhone create shared records.
    func signIn(server: URL, password: String) async throws -> ServerSetup {
        var request = URLRequest(url: server.appending(path: "v1/bots").appending(path: "login"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(LoginRequest(password: password))
        let (data, response) = try await send(request)
        switch response.statusCode {
        case 200:
            guard let body = try? JSONDecoder().decode(LoginResponse.self, from: data),
                  let token = try? SharedBotSettings.accessToken(body.token) else { throw SharedBotError.unavailable }
            return ServerSetup(server: server, token: token)
        case 401: throw SharedBotError.wrongPassword
        case 429: throw SharedBotError.signInLocked
        case 404: throw SharedBotError.passwordSignInOff
        default: throw SharedBotError.unavailable
        }
    }

    /// Confirms a setup code without creating anything.
    func checkSetup(_ setup: ServerSetup) async throws {
        _ = try await setupRequest("setup-check", setup: setup, expectedStatus: 204)
    }

    /// Creates a new shared Bot record. Nothing is stored on the server until a phone uses it.
    func createSharedBot(_ setup: ServerSetup) async throws -> BotEnrollment {
        let data = try await setupRequest("create", setup: setup, expectedStatus: 201)
        guard let record = try? JSONDecoder().decode(CreatedRecord.self, from: data),
              let token = try? SharedBotSettings.accessToken(record.token) else { throw SharedBotError.unavailable }
        return BotEnrollment(server: setup.server.absoluteString, id: record.id, token: token)
    }

    private func setupRequest(_ operation: String, setup: ServerSetup, expectedStatus: Int) async throws -> Data {
        var request = URLRequest(url: setup.server.appending(path: "v1/bots").appending(path: operation))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(setup.token)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        let (data, response) = try await send(request)
        switch response.statusCode {
        case expectedStatus: return data
        case 401, 403, 404: throw SharedBotError.setupRejected
        default: throw SharedBotError.unavailable
        }
    }

    private func send(_ request: URLRequest, session: URLSession = SharedBotAPI.session) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw SharedBotError.unavailable
        }
        guard let http = response as? HTTPURLResponse, data.count <= 4096 else { throw SharedBotError.unavailable }
        return (data, http)
    }

    func verify(_ settings: SharedBotSettings, token: String) async throws {
        _ = try await request("verify", settings: settings, token: token,
                              body: Data("{}".utf8), expectedStatus: 204)
    }

    func claim(_ settings: SharedBotSettings) async throws -> SharedBotLease {
        let token = try SharedBotCredentials.read(settings.credentialID)
        let id = UUID()
        let body = try JSONEncoder().encode(LeaseRequest(requestID: id.uuidString.lowercased()))
        let started = ContinuousClock.now
        let data = try await request("claim", settings: settings, token: token, body: body, expectedStatus: 200)
        guard let response = try? JSONDecoder().decode(ClaimResponse.self, from: data),
              (1...90_000).contains(response.leaseMilliseconds) else { throw SharedBotError.unavailable }
        // Use local monotonic time from before the request. Time in transit can only shorten this lease.
        return SharedBotLease(requestID: id, recentActivity: response.recentActivity,
                              deadline: started + .milliseconds(response.leaseMilliseconds))
    }

    func finish(_ settings: SharedBotSettings, lease: SharedBotLease, possibleWrite: Bool,
                direction: BotDirection?) async throws {
        let token = try SharedBotCredentials.read(settings.credentialID)
        let body = try JSONEncoder().encode(LeaseRequest(requestID: lease.requestID.uuidString.lowercased(),
                                                        possibleWrite: possibleWrite,
                                                        direction: possibleWrite ? direction : nil))
        _ = try await request("finish", settings: settings, token: token, body: body, expectedStatus: 204)
    }

    func status(_ settings: SharedBotSettings) async throws -> SharedBotStatus {
        let token = try SharedBotCredentials.read(settings.credentialID)
        let data = try await request("status", settings: settings, token: token, body: Data("{}".utf8), expectedStatus: 200)
        return try JSONDecoder().decode(ManualResponse.self, from: data).status
    }

    func watch(_ settings: SharedBotSettings, cursor: String?) async throws -> (status: SharedBotStatus, cursor: String)? {
        if let cursor, !Self.isValidCursor(cursor) { throw SharedBotError.unavailable }
        let token = try SharedBotCredentials.read(settings.credentialID)
        let body = try JSONEncoder().encode(WatchRequest(cursor: cursor))
        let (data, http) = try await post("watch", settings: settings, token: token, body: body,
                                          session: Self.watchSession)
        switch http.statusCode {
        case 200:
            guard let status = try? JSONDecoder().decode(ManualResponse.self, from: data).status,
                  let next = try? JSONDecoder().decode(CursorField.self, from: data).cursor,
                  Self.isValidCursor(next) else { throw SharedBotError.unavailable }
            return (status, next)
        case 404: return nil
        case 401, 403: throw SharedBotError.rejected
        default: throw SharedBotError.unavailable
        }
    }

    func recordManualState(_ direction: BotDirection, id: UUID, settings: SharedBotSettings) async throws -> ManualBotState {
        let token = try SharedBotCredentials.read(settings.credentialID)
        let body = try JSONEncoder().encode(ManualRequest(requestID: id.uuidString.lowercased(), direction: direction))
        let data = try await request("manual", settings: settings, token: token, body: body, expectedStatus: 200)
        guard let state = try JSONDecoder().decode(ManualResponse.self, from: data).report?.state,
              state.id == id, state.direction == direction else { throw SharedBotError.unavailable }
        return state
    }

    private func request(_ operation: String, settings: SharedBotSettings, token: String,
                         body: Data, expectedStatus: Int) async throws -> Data {
        let (data, http) = try await post(operation, settings: settings, token: token, body: body)
        switch http.statusCode {
        case expectedStatus: return data
        case 401, 403: throw SharedBotError.rejected
        case 409 where operation == "claim" || operation == "manual": throw SharedBotError.busy
        case 409: throw SharedBotError.expired
        default: throw SharedBotError.unavailable
        }
    }

    private func post(_ operation: String, settings: SharedBotSettings, token: String, body: Data,
                      session: URLSession = SharedBotAPI.session) async throws -> (Data, HTTPURLResponse) {
        let url = settings.server.appending(path: "v1/bots")
            .appending(path: settings.sharedID.uuidString.lowercased())
            .appending(path: operation)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body
        return try await send(request, session: session)
    }
}
