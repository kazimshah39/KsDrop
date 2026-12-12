import Foundation
import Observation
import Security

struct CloudflareOAuthTokens: Decodable, Sendable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int?
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", tokenType = "token_type"
        case expiresIn = "expires_in", refreshToken = "refresh_token"
    }
}

struct CloudflareOAuthEndpoint: Sendable {
    enum Failure: Error, Equatable { case invalidGrant, refreshUnavailable }
    var session: URLSession = CloudflareHTTP.direct

    func refresh(_ token: String, clientID: String) async throws -> CloudflareOAuthTokens {
        try await exchange(fields: [("grant_type", "refresh_token"), ("client_id", clientID), ("refresh_token", token)])
    }

    func exchange(fields: [(String, String)]) async throws -> CloudflareOAuthTokens {
        let (body, status) = try await post(path: "token", fields: fields)
        if (400...401).contains(status) {
            struct OAuthError: Decodable { let error: String }
            let code = (try? JSONDecoder().decode(OAuthError.self, from: body))?.error
            if code == "invalid_grant" { throw Failure.invalidGrant }
            if code == "unauthorized_client" || code == "unsupported_grant_type" { throw Failure.refreshUnavailable }
        }
        guard status == 200, let tokens = try? JSONDecoder().decode(CloudflareOAuthTokens.self, from: body),
              tokens.tokenType.lowercased() == "bearer", !tokens.accessToken.isEmpty else {
            throw SetupIssue("Cloudflare couldn’t renew or complete sign-in. Try again.")
        }
        return tokens
    }

    private func post(path: String, fields: [(String, String)]) async throws -> (Data, Int) {
        var request = URLRequest(url: URL(string: "https://dash.cloudflare.com/oauth2/\(path)")!, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: safe) ?? "")
        }.joined(separator: "&").utf8)
        let (data, reply) = try await session.data(for: request)
        return (data, (reply as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// The refresh token is separate from the bucket keys and never synced or exported.
struct CloudflareRefreshCredential: Codable, Equatable, Sendable {
    let clientID: String
    let scopes: String
    let token: String
}

struct CloudflareSessionKeychain {
    private static let query: [String: String] = [kSecClass as String: kSecClassGenericPassword as String,
                                                 kSecAttrService as String: "com.ksdrop.mac.cloudflare",
                                                 kSecAttrAccount as String: "refresh"]

    static func load() throws -> CloudflareRefreshCredential? {
        var request: [String: Any] = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let credential = try? JSONDecoder().decode(CloudflareRefreshCredential.self, from: data) else { throw issue() }
        return credential
    }

    static func save(_ credential: CloudflareRefreshCredential?) throws {
        var request: [String: Any] = query
        guard let credential else {
            let status = SecItemDelete(request as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw issue() }
            return
        }
        let data = try JSONEncoder().encode(credential)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(request as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecValueData as String] = data
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw issue() }
    }

    private static func issue() -> SetupIssue {
        SetupIssue("Couldn’t access Cloudflare sign-in in Keychain. Unlock your Mac and try again.")
    }
}

/// Management credentials are kept here only. R2 data-plane keys never use this session.
@MainActor @Observable
final class CloudflareSession {
    private struct Access {
        let token: String
        let expiresAt: Date
    }

    @ObservationIgnored private let configuration: () throws -> CloudflareOAuthConfiguration
    @ObservationIgnored private let load: () throws -> CloudflareRefreshCredential?
    @ObservationIgnored private let save: (CloudflareRefreshCredential?) throws -> Void
    @ObservationIgnored private let authorize: (CloudflareOAuthConfiguration) async throws -> CloudflareOAuthTokens
    @ObservationIgnored private let renew: (String, String) async throws -> CloudflareOAuthTokens
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var access: Access?
    @ObservationIgnored private var pending: (id: UUID, task: Task<String, any Error>)?
    @ObservationIgnored private var interactive = false
    @ObservationIgnored private var allowBrowser = true
    @ObservationIgnored private var offlineUnavailable = false
    private(set) var hasSignIn = false

    init(configuration: @escaping () throws -> CloudflareOAuthConfiguration = { try .load() },
         load: @escaping () throws -> CloudflareRefreshCredential? = CloudflareSessionKeychain.load,
         save: @escaping (CloudflareRefreshCredential?) throws -> Void = CloudflareSessionKeychain.save,
         authorize: @escaping (CloudflareOAuthConfiguration) async throws -> CloudflareOAuthTokens,
         renew: @escaping (String, String) async throws -> CloudflareOAuthTokens = { try await CloudflareOAuthEndpoint().refresh($0, clientID: $1) },
         now: @escaping () -> Date = { .now }) {
        self.configuration = configuration
        self.load = load
        self.save = save
        self.authorize = authorize
        self.renew = renew
        self.now = now
        if let config = try? configuration(), config.allowsOfflineAccess,
           let stored = try? load(), stored.clientID == config.clientID, stored.scopes == config.scopes {
            hasSignIn = true
        }
    }

    /// Share a single renewal even when one Cloudflare action makes parallel API calls.
    func accessToken(interactive allowed: Bool = true, onSignIn: @escaping @MainActor () -> Void) async throws -> String {
        try Task.checkCancellation()
        if let access, access.expiresAt > now() { return access.token }
        guard allowed else { throw SetupIssue("Cloudflare sign-in expired. Start this settings action again.") }
        if let pending {
            let token = try await pending.task.value
            try Task.checkCancellation()
            return token
        }
        let id = UUID()
        allowBrowser = true
        let task = Task { try await resolve(onSignIn: onSignIn) }
        pending = (id, task)
        defer { pending = nil; interactive = false }
        let token = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { @MainActor in
                // If refresh is in flight, let it persist the rotated credential. Any
                // later browser fallback for this cancelled action is suppressed.
                guard self.pending?.id == id else { return }
                self.allowBrowser = false
                if self.interactive { task.cancel() }
            }
        }
        try Task.checkCancellation()
        return token
    }

    func forget() throws {
        guard pending == nil else { throw SetupIssue("Wait for Cloudflare sign-in to finish, then try again.") }
        try save(nil)
        access = nil
        hasSignIn = false
    }

    func rejectAccessToken(_ token: String) {
        if access?.token == token { access = nil }
    }

    private func resolve(onSignIn: @escaping @MainActor () -> Void) async throws -> String {
        var config = try configuration()
        config.allowsOfflineAccess = config.allowsOfflineAccess && !offlineUnavailable
        if config.allowsOfflineAccess, let stored = try load(), stored.clientID == config.clientID,
           stored.scopes == config.scopes {
            do {
                let tokens = try await renew(stored.token, config.clientID)
                return try remember(tokens, config: config, previous: stored.token)
            } catch CloudflareOAuthEndpoint.Failure.invalidGrant {
                try save(nil)
                hasSignIn = false
            } catch CloudflareOAuthEndpoint.Failure.refreshUnavailable {
                try save(nil)
                hasSignIn = false
                offlineUnavailable = true
                config.allowsOfflineAccess = false
            }
        }
        try Task.checkCancellation()
        guard allowBrowser else { throw CancellationError() }
        interactive = true
        onSignIn()
        do {
            let tokens = try await authorize(config)
            let token = try remember(tokens, config: config, previous: nil)
            try Task.checkCancellation()
            return token
        } catch is CloudflareOAuthEndpoint.Failure {
            throw SetupIssue("Cloudflare couldn’t complete sign-in. Connect again.")
        }
    }

    private func remember(_ tokens: CloudflareOAuthTokens, config: CloudflareOAuthConfiguration, previous: String?) throws -> String {
        if config.allowsOfflineAccess, let refresh = tokens.refreshToken.flatMap({ $0.isEmpty ? nil : $0 }) ?? previous {
            try save(.init(clientID: config.clientID, scopes: config.scopes, token: refresh))
        }
        // If the provider omits the lifetime, briefly reuse the token; a 401 clears it.
        let expiry = max(1, tokens.expiresIn ?? 60)
        access = .init(token: tokens.accessToken, expiresAt: now().addingTimeInterval(Double(expiry - min(60, expiry / 10))))
        hasSignIn = true
        return tokens.accessToken
    }
}
