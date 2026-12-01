import Foundation
import Security

struct SharedBotSettings: Codable, Equatable, Sendable {
    let server: URL
    let sharedID: UUID
    let credentialID: UUID

    static func serverURL(_ value: String) throws -> URL {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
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

struct BotEnrollment: Codable, Equatable, Sendable {
    private static let prefix = "bot-controller-v1:"

    let server: String
    let id: UUID
    let token: String

    func code() throws -> String {
        Self.prefix + (try JSONEncoder().encode(self)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ raw: String) throws -> Self {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.hasPrefix(prefix), input.utf8.count <= 4096 else { throw SharedBotError.invalidEnrollment }
        var encoded = String(input.dropFirst(prefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded), let entry = try? JSONDecoder().decode(Self.self, from: data),
              let server = try? SharedBotSettings.serverURL(entry.server),
              let token = try? SharedBotSettings.accessToken(entry.token) else { throw SharedBotError.invalidEnrollment }
        return Self(server: server.absoluteString, id: entry.id, token: token)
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
    case invalidEnrollment, invalidServer, invalidID, invalidToken, keychain, rejected, busy, expired, unavailable

    var errorDescription: String? {
        switch self {
        case .invalidEnrollment: "Enter a complete Bot Controller enrollment code."
        case .invalidServer: "Enter an HTTPS address for the coordination server."
        case .invalidID: "Enter the shared Bot ID issued for this physical Bot."
        case .invalidToken: "Enter the 64-character access token issued for this shared Bot."
        case .keychain: "The saved access token is unavailable. Check Shared command timing in Bot details."
        case .rejected: "The coordination server rejected the access token for this shared Bot."
        case .busy: "Another phone may be using this Bot. Wait for its request to finish."
        case .expired: "The shared command reservation expired before the Bluetooth write."
        case .unavailable: "The shared timing server is unavailable. Check Shared command timing in Bot details."
        }
    }
}

enum SharedBotCredentials {
    private static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "BotController.SharedCommandTiming",
            kSecAttrAccount as String: id.uuidString
        ]
    }

    static func save(_ token: String, for id: UUID) throws {
        var request = query(id)
        request[kSecValueData as String] = Data(token.utf8)
        request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else { throw SharedBotError.keychain }
    }

    static func read(_ id: UUID) throws -> String {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, let token = String(data: data, encoding: .utf8) else {
            throw SharedBotError.keychain
        }
        return token
    }

    static func delete(_ id: UUID) {
        SecItemDelete(query(id) as CFDictionary)
    }
}

protocol SharedBotCoordinating: Sendable {
    func claim(_ settings: SharedBotSettings) async throws -> SharedBotLease
    func finish(_ settings: SharedBotSettings, lease: SharedBotLease, possibleWrite: Bool) async throws
}

protocol SharedBotStateManaging: Sendable {
    func manualState(_ settings: SharedBotSettings) async throws -> ManualBotState?
    func recordManualState(_ direction: BotDirection, id: UUID, settings: SharedBotSettings) async throws -> ManualBotState
}

struct SharedBotAPI: SharedBotCoordinating, SharedBotStateManaging {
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

        enum CodingKeys: String, CodingKey {
            case requestID = "request_id"
            case possibleWrite = "possible_write"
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

    private struct ManualResponse: Decodable {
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

        let report: Report?

        enum CodingKeys: String, CodingKey {
            case report = "manual_state"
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

    func finish(_ settings: SharedBotSettings, lease: SharedBotLease, possibleWrite: Bool) async throws {
        let token = try SharedBotCredentials.read(settings.credentialID)
        let body = try JSONEncoder().encode(LeaseRequest(requestID: lease.requestID.uuidString.lowercased(),
                                                        possibleWrite: possibleWrite))
        _ = try await request("finish", settings: settings, token: token, body: body, expectedStatus: 204)
    }

    func manualState(_ settings: SharedBotSettings) async throws -> ManualBotState? {
        let token = try SharedBotCredentials.read(settings.credentialID)
        let data = try await request("status", settings: settings, token: token, body: Data("{}".utf8), expectedStatus: 200)
        return try JSONDecoder().decode(ManualResponse.self, from: data).report?.state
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
        let url = settings.server.appending(path: "v1/bots")
            .appending(path: settings.sharedID.uuidString.lowercased())
            .appending(path: operation)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw SharedBotError.unavailable
        }
        guard let http = response as? HTTPURLResponse, data.count <= 4096 else { throw SharedBotError.unavailable }
        switch http.statusCode {
        case expectedStatus: return data
        case 401, 403: throw SharedBotError.rejected
        case 409 where operation == "claim" || operation == "manual": throw SharedBotError.busy
        case 409: throw SharedBotError.expired
        default: throw SharedBotError.unavailable
        }
    }
}
