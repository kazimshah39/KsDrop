import Foundation
import Security

struct R2Connection: Codable, Equatable, Sendable {
    let accountID: String
    let bucket: String
    let domain: String
    let accessKeyID: String

    init(accountID: String, bucket: String, domain: String, accessKeyID: String) throws {
        let account = accountID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let accessKey = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard account.wholeMatch(of: #/[0-9a-f]{32}/#) != nil else {
            throw SetupIssue("Enter your 32-character Cloudflare account ID.")
        }
        guard bucket.wholeMatch(of: #/[a-z0-9][a-z0-9-]{1,61}[a-z0-9]/#) != nil else {
            throw SetupIssue("Enter an R2 bucket name (3–63 lowercase letters, numbers, or hyphens).")
        }
        guard !accessKey.isEmpty else { throw SetupIssue("Enter the R2 access key ID.") }
        guard let parts = URLComponents(string: address.contains("://") ? address : "https://\(address)"),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              host.wholeMatch(of: #/[a-z0-9.-]+\.[a-z][a-z0-9-]*/#) != nil,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-"
              }), parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/", parts.query == nil, parts.fragment == nil,
              Self.isAllowedDeliveryHost(host) else {
            throw SetupIssue("Enter the bucket’s public custom domain, such as files.example.com.")
        }
        self.accountID = account
        self.bucket = bucket
        self.domain = "https://\(host)"
        self.accessKeyID = accessKey
    }

    private static func isAllowedDeliveryHost(_ host: String) -> Bool {
        if host == "r2.dev" || host.hasSuffix(".r2.dev") {
            // Cloudflare rate-limits these addresses and reserves them for development.
            #if DEBUG
            return host.wholeMatch(of: #/pub-[a-f0-9]{32}\.r2\.dev/#) != nil
            #else
            return false
            #endif
        }
        return host != "r2.cloudflarestorage.com" && !host.hasSuffix(".r2.cloudflarestorage.com")
    }

    var endpoint: String { "https://\(accountID).r2.cloudflarestorage.com" }

    func publicURL(for key: String) throws -> URL {
        // A literal #, ?, or % in the object name is part of the URL path, never
        // a fragment, query, or pre-existing escape. Keep the prefix separator.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        guard let path = key.addingPercentEncoding(withAllowedCharacters: allowed),
              let result = URL(string: "\(domain)/\(path)", encodingInvalidCharacters: false) else {
            throw SetupIssue("KsDrop couldn’t build the public URL for this file.")
        }
        return result
    }
}

struct SetupIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Store the connection and credential atomically in one Keychain item. A failed
/// settings edit must not destroy the previously working connection.
struct SavedR2Connection: Codable, Sendable {
    let connection: R2Connection
    let secret: String
    let provisionedByKsDrop: Bool?

    init(connection: R2Connection, secret: String, provisionedByKsDrop: Bool? = nil) {
        self.connection = connection
        self.secret = secret
        self.provisionedByKsDrop = provisionedByKsDrop
    }
}

enum R2Keychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.ksdrop.mac.r2",
         kSecAttrAccount as String: "upload"]
    }

    static func load() throws -> SavedR2Connection? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw issue(status) }
        return try JSONDecoder().decode(SavedR2Connection.self, from: data)
    }

    static func save(_ saved: SavedR2Connection) throws {
        let data = try JSONEncoder().encode(saved)
        let values = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = data
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw issue(status) }
    }

    private static func issue(_ status: OSStatus) -> SetupIssue {
        SetupIssue("KsDrop couldn’t access its storage settings in Keychain (\(status)).")
    }
}
