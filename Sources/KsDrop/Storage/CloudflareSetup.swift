import CryptoKit
import Foundation

/// The Cloudflare management token lives only for the setup session. Uploads
/// use the separate bucket-only S3 key returned by setup.
struct CloudflareSetup: Sendable {
    struct Account: Decodable, Identifiable, Sendable {
        let id: String
        let name: String
    }

    struct Bucket: Decodable, Identifiable, Sendable {
        let name: String
        var id: String { name }
    }

    struct Domain: Decodable, Identifiable, Sendable {
        let domain: String
        let zoneId: String?
        let enabled: Bool
        private let status: Status?
        var id: String { domain }
        // R2 can report a pending certificate while a valid zone certificate already serves the bucket.
        // The live HTTPS upload and privacy probes still have to pass before the connection is saved.
        var canVerify: Bool {
            enabled && status?.ownership == "active" && (status?.ssl == "active" || status?.ssl == "pending")
        }

        private struct Status: Decodable, Sendable {
            let ownership: String?
            let ssl: String?
        }
    }

    struct Selection: Sendable {
        let account: Account
        let bucket: Bucket
        let domain: Domain
    }

    private let http: CloudflareHTTP
    private let accessToken: String
    private let verifyPublicUpload: @Sendable (SavedR2Connection) async throws -> Void
    private let verifyRequests: @Sendable (SavedR2Connection, String, [String]) async throws -> FileRequestSetupChecks
    private let propagationDelays: [Duration]
    private static let itemWrite = "Workers R2 Storage Bucket Item Write"

    init(accessToken: String, session: URLSession? = nil,
         verifyPublicUpload: @escaping @Sendable (SavedR2Connection) async throws -> Void = { try await R2Uploader($0).verifyConnection() },
         verifyRequests: @escaping @Sendable (SavedR2Connection, String, [String]) async throws -> FileRequestSetupChecks = {
             try await R2Uploader($0).verifyFileRequests(origin: $1, additionalPublicHosts: $2)
         }, propagationDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(12)]) {
        self.accessToken = accessToken
        http = CloudflareHTTP(session: session)
        self.verifyPublicUpload = verifyPublicUpload
        self.verifyRequests = verifyRequests
        self.propagationDelays = propagationDelays
    }

    func accounts() async throws -> [Account] {
        var accounts: [Account] = []
        for page in 1...100 {
            let response: CloudflareEnvelope<[Account]> = try await call(
                ["accounts"], query: [.init(name: "page", value: String(page)), .init(name: "per_page", value: "50")],
                action: "list your Cloudflare accounts"
            )
            let items = try response.value()
            accounts += items
            if items.count < 50 || response.resultInfo?.totalPages == page { return accounts }
        }
        throw SetupIssue("Too many Cloudflare accounts to list. Sign in and approve a single account.")
    }

    func buckets(_ account: Account) async throws -> [Bucket] {
        var buckets: [Bucket] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            var query = [URLQueryItem(name: "per_page", value: "100")]
            if let cursor { query.append(.init(name: "cursor", value: cursor)) }
            let response: CloudflareEnvelope<BucketList> = try await call(["accounts", account.id, "r2", "buckets"], query: query, action: "list R2 buckets")
            buckets += try response.value().buckets
            cursor = response.resultInfo?.cursor
            if let cursor, !cursor.isEmpty, !seen.insert(cursor).inserted {
                throw SetupIssue("Cloudflare returned the same bucket page twice. Try again.")
            }
        } while cursor?.isEmpty == false
        return buckets
    }

    func domains(account: Account, bucket: Bucket) async throws -> [Domain] {
        let path = bucketPath(account: account, bucket: bucket) + ["domains", "custom"]
        let results: DomainList = try await get(path, action: "list the bucket’s public domains")
        return results.domains
    }

    func publicDevelopmentURL(account: Account, bucket: Bucket) async throws -> Bool {
        let state: ManagedDomain = try await get(bucketPath(account: account, bucket: bucket) + ["domains", "managed"], action: "check the public r2.dev address")
        return state.enabled
    }

    /// No access policy changes until the R2 key works and the ordinary public URL is verified.
    func provision(_ selection: Selection, allowDisableDevelopmentURL: Bool, existing: SavedR2Connection?, origin: String,
                   commit: @MainActor @Sendable (SavedR2Connection) throws -> Void) async throws {
        let path = bucketPath(account: selection.account, bucket: selection.bucket)
        let enabled = try await domains(account: selection.account, bucket: selection.bucket).filter(\.enabled)
        guard enabled.contains(where: { $0.domain == selection.domain.domain && $0.canVerify }), !enabled.isEmpty,
              enabled.allSatisfy({ $0.canVerify && Self.validID($0.zoneId) }) else {
            throw SetupIssue("The bucket needs active Cloudflare domains before KsDrop can protect received files.")
        }
        let publicDev = try await publicDevelopmentURL(account: selection.account, bucket: selection.bucket)
        guard !publicDev || allowDisableDevelopmentURL else {
            throw SetupIssue("The public r2.dev address is on. Allow KsDrop to turn it off before connecting.")
        }

        let existingMatches = existing?.provisionedByKsDrop == true && existing?.connection.accountID == selection.account.id && existing?.connection.bucket == selection.bucket.name
        var newKey: IssuedKey?
        do {
            let key: IssuedKey
            if existingMatches, let existing {
                key = .init(id: existing.connection.accessKeyID, secret: existing.secret)
            } else {
                key = try await issueKey(account: selection.account, bucket: selection.bucket)
                newKey = key
            }
            let connection = try R2Connection(accountID: selection.account.id, bucket: selection.bucket.name,
                                              domain: selection.domain.domain, accessKeyID: key.id)
            let saved = SavedR2Connection(connection: connection, secret: key.secret, provisionedByKsDrop: true)
            try await verifyUploadKey(saved, newlyIssued: newKey != nil)

            for (zone, domains) in Dictionary(grouping: enabled, by: { $0.zoneId ?? "" }).sorted(by: { $0.key < $1.key }) {
                try await ensureBlock(zone: zone, account: selection.account, bucket: selection.bucket, hosts: domains.map(\.domain))
            }
            try await ensureCORS(path: path, origin: origin)
            if publicDev {
                let state: ManagedDomain = try await mutate(path + ["domains", "managed"], method: "PUT", body: ["enabled": false], action: "turn off public r2.dev access")
                guard !state.enabled else { throw SetupIssue("Cloudflare didn’t turn off the public r2.dev address.") }
            }
            // Detect a domain added or re-enabled during setup. Direct R2 routes are all known here;
            // unrelated custom Workers serving a bucket cannot be inferred from this list.
            let now = try await domains(account: selection.account, bucket: selection.bucket).filter(\.enabled)
            guard Set(now.map(\.domain)) == Set(enabled.map(\.domain)), now.allSatisfy(\.canVerify),
                  try await !publicDevelopmentURL(account: selection.account, bucket: selection.bucket) else {
                throw SetupIssue("The bucket’s public routes changed during setup. Try again.")
            }
            try await verifyGuestSetup(saved, origin: origin, hosts: enabled.map(\.domain))
            try Task.checkCancellation()
            // Do not revoke a previously used key here: its outstanding request links can still be valid.
            try await commit(saved)
        } catch {
            if let newKey {
                // Still attempt cleanup when the user cancels the setup task.
                do {
                    try await Task.detached { try await revokeKey(newKey.id, account: selection.account) }.value
                } catch let cleanup {
                    throw SetupIssue("\(error.localizedDescription) Cloudflare couldn’t remove the unused KsDrop upload key for \(selection.bucket.name): \(cleanup.localizedDescription)")
                }
            }
            throw error
        }
    }

    private func verifyUploadKey(_ saved: SavedR2Connection, newlyIssued: Bool) async throws {
        // A successful token creation can precede the key becoming usable at the S3 endpoint.
        for delay in (newlyIssued ? propagationDelays : []) {
            do { return try await verifyPublicUpload(saved) }
            catch where R2Issue.statusCode(error).map({ $0 == 401 || $0 == 403 }) == true { try await Task.sleep(for: delay) }
        }
        try await verifyPublicUpload(saved)
    }

    private func verifyGuestSetup(_ saved: SavedR2Connection, origin: String, hosts: [String]) async throws {
        // Test again while freshly written Cloudflare rules reach the public edge. Never enable requests on a failed probe.
        var failure: String?
        for delay in [.zero] + propagationDelays {
            if delay > .zero { try await Task.sleep(for: delay) }
            let checks = try await verifyRequests(saved, origin, hosts)
            failure = [checks.privacy, checks.browserUploads].compactMap { check -> String? in
                if case .needsAttention(let message) = check { return message }
                return nil
            }.first
            if failure == nil { return }
        }
        if let failure { throw SetupIssue(failure) }
    }

    private func issueKey(account: Account, bucket: Bucket) async throws -> IssuedKey {
        let path = ["accounts", account.id, "tokens"]
        let reply: CloudflareEnvelope<[PermissionGroup]> = try await call(path + ["permission_groups"],
            query: [.init(name: "name", value: Self.itemWrite)], action: "find the bucket-only upload permission")
        guard let group = try reply.value().first(where: { $0.name == Self.itemWrite }), Self.validID(group.id) else {
            throw SetupIssue("Cloudflare didn’t offer a bucket-only upload key for this account.")
        }
        guard Self.validID(account.id), bucket.name.wholeMatch(of: #/[a-z0-9][a-z0-9-]{1,61}[a-z0-9]/#) != nil else {
            throw SetupIssue("Cloudflare returned an invalid account or bucket name.")
        }
        let resource = "com.cloudflare.edge.r2.bucket.\(account.id)_default_\(bucket.name)"
        let body = KeyRequest(name: "KsDrop · \(bucket.name)", policies: [.init(effect: "allow", resources: [resource: "*"], permission_groups: [.init(id: group.id)])])
        let token: CreatedToken = try await mutate(path, method: "POST", body: body, action: "create a bucket-only upload key")
        guard Self.validID(token.id), !token.value.isEmpty else { throw SetupIssue("Cloudflare returned an incomplete upload key.") }
        let secret = SHA256.hash(data: Data(token.value.utf8)).map { String(format: "%02x", $0) }.joined()
        return IssuedKey(id: token.id, secret: secret)
    }

    private func revokeKey(_ id: String, account: Account) async throws {
        let _: CloudflareEnvelope<EmptyResult> = try await call(["accounts", account.id, "tokens", id], method: "DELETE", action: "remove the unused upload key")
    }

    private func ensureBlock(zone: String, account: Account, bucket: Bucket, hosts: [String]) async throws {
        // Validate strings before including them in a rules expression.
        for host in hosts {
            let config = try R2Connection(accountID: account.id, bucket: bucket.name, domain: host, accessKeyID: "placeholder")
            guard config.domain == "https://\(host)" else { throw SetupIssue("Cloudflare returned an invalid public domain.") }
        }
        let phase = "http_request_firewall_custom"
        let base = ["zones", zone, "rulesets"]
        let reference = "ksdrop_requests_" + SHA256.hash(data: Data("\(account.id)/\(bucket.name)".utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        let hostExpression = hosts.sorted().map { "http.host eq \"\($0)\"" }.joined(separator: " or ")
        let rule = WAFRule(id: nil, ref: reference, action: "block", expression: "(\(hostExpression)) and starts_with(http.request.uri.path, \"/\(FileRequest.prefix)\")",
                           description: "KsDrop · Keep received files private", enabled: true, position: .init(index: 1))
        let ruleset: Ruleset?
        do { ruleset = try await get(base + ["phases", phase, "entrypoint"], action: "read the domain’s Security Rules") }
        catch let error as CloudflareFailure where error.status == 404 { ruleset = nil }
        if let ruleset {
            let rules = base + [ruleset.id, "rules"]
            if let current = ruleset.rules.first(where: { $0.ref == reference }), let id = current.id {
                if ruleset.rules.first?.id == id, current.action == rule.action, current.expression == rule.expression, current.enabled == true { return }
                let _: Ruleset = try await mutate(rules + [id], method: "PATCH", body: rule, action: "update KsDrop’s private-files rule")
            } else {
                let _: Ruleset = try await mutate(rules, method: "POST", body: rule, action: "add KsDrop’s private-files rule")
            }
        } else {
            let first = WAFRule(id: nil, ref: rule.ref, action: rule.action, expression: rule.expression, description: rule.description, enabled: true, position: nil)
            let _: Ruleset = try await mutate(base, method: "POST", body: NewRuleset(name: "Cloudflare custom rules", kind: "zone", phase: phase, rules: [first]), action: "create the private-files rule")
        }
    }

    private func ensureCORS(path: [String], origin: String) async throws {
        let cors = path + ["cors"]
        let required = ["content-type", "if-none-match", "content-disposition"]
        let rule: [String: Any] = ["id": "KsDrop File Requests", "allowed": ["origins": [origin], "methods": ["PUT"], "headers": required], "maxAgeSeconds": 3600]
        // Preserve unknown Cloudflare fields instead of decoding and re-encoding a smaller schema.
        let current = try await corsRules(cors)
        let merged = try Self.mergeCORS(current, rule: rule)
        guard let merged else { return }
        let data = try JSONSerialization.data(withJSONObject: ["rules": merged], options: .sortedKeys)
        let latest = try await corsRules(cors)
        guard try Self.corsSnapshot(current) == Self.corsSnapshot(latest) else {
            throw SetupIssue("The CORS policy changed during setup. Try again so existing rules stay intact.")
        }
        let _: CloudflareEnvelope<EmptyResult> = try await call(cors, method: "PUT", body: data, action: "allow browser uploads")
    }

    static func mergeCORS(_ current: Data, rule: [String: Any]) throws -> [[String: Any]]? {
        let rules = try decodeCORS(current)
        guard let wanted = rule["allowed"] as? [String: [String]], let origin = wanted["origins"]?.first,
              let headers = wanted["headers"] else { throw SetupIssue("KsDrop couldn’t build its browser upload rule.") }
        // An exact-origin, complete rule first avoids an earlier partial rule shadowing it.
        let firstMatch = rules.first { item in
            guard let allow = item["allowed"] as? [String: [String]], allow["methods"]?.contains("PUT") == true else { return false }
            return allow["origins"]?.contains(where: { $0 == origin || $0.contains("*") }) == true
        }
        if let allow = firstMatch?["allowed"] as? [String: [String]], allow["origins"]?.contains(origin) == true,
           Set(headers).isSubset(of: Set((allow["headers"] ?? []).map { $0.lowercased() })) { return nil }
        let id = rule["id"] as? String
        return [rule] + rules.filter { id == nil || $0["id"] as? String != id }
    }

    private static func decodeCORS(_ data: Data) throws -> [[String: Any]] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rules = (json["result"] as? [String: Any])?["rules"] as? [[String: Any]] else {
            throw SetupIssue("KsDrop couldn’t read the CORS rules. No existing rules were replaced.")
        }
        return rules
    }

    private static func corsSnapshot(_ data: Data) throws -> Data {
        try JSONSerialization.data(withJSONObject: decodeCORS(data), options: .sortedKeys)
    }

    private func corsRules(_ path: [String]) async throws -> Data {
        do { return try await http.api(path, token: accessToken, action: "read the CORS policy") }
        catch let error as CloudflareFailure where error.status == 404 && error.codes.contains(10059) {
            return Data(#"{"result":{"rules":[]}}"#.utf8)
        }
    }

    private func bucketPath(account: Account, bucket: Bucket) -> [String] { ["accounts", account.id, "r2", "buckets", bucket.name] }
    static func validID(_ id: String?) -> Bool { id?.wholeMatch(of: #/[a-fA-F0-9]{32}/#) != nil }

    private func call<T: Decodable>(_ path: [String], method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
                                    action: String) async throws -> CloudflareEnvelope<T> {
        let data = try await http.api(path, method: method, query: query, body: body, token: accessToken, action: action)
        do { return try JSONDecoder().decode(CloudflareEnvelope<T>.self, from: data) }
        catch { throw SetupIssue("Cloudflare sent an unexpected response while trying to \(action).") }
    }

    private func get<T: Decodable>(_ path: [String], action: String) async throws -> T { try await call(path, action: action).value() }
    private func mutate<T: Decodable, B: Encodable>(_ path: [String], method: String, body: B, action: String) async throws -> T {
        try await call(path, method: method, body: JSONEncoder().encode(body), action: action).value()
    }

    private struct EmptyResult: Decodable {}
    private struct BucketList: Decodable { let buckets: [Bucket] }
    private struct DomainList: Decodable { let domains: [Domain] }
    private struct ManagedDomain: Decodable { let enabled: Bool }
    private struct PermissionGroup: Decodable { let id: String; let name: String }
    private struct CreatedToken: Decodable { let id: String; let value: String }
    private struct IssuedKey: Sendable { let id: String; let secret: String }
    private struct KeyRequest: Encodable {
        struct Policy: Encodable {
            struct Permission: Encodable { let id: String }
            let effect: String
            let resources: [String: String]
            let permission_groups: [Permission]
        }
        let name: String
        let policies: [Policy]
    }
    private struct Ruleset: Decodable { let id: String; let rules: [WAFRule] }
    private struct NewRuleset: Encodable { let name: String; let kind: String; let phase: String; let rules: [WAFRule] }
    private struct WAFRule: Codable {
        struct Position: Codable { let index: Int }
        let id: String?
        let ref: String?
        let action: String
        let expression: String
        let description: String?
        let enabled: Bool?
        let position: Position?
    }
}

private struct CloudflareEnvelope<T: Decodable>: Decodable {
    struct ResultInfo: Decodable {
        let cursor: String?
        let totalPages: Int?
        enum CodingKeys: String, CodingKey { case cursor; case totalPages = "total_pages" }
    }
    let result: T?
    let resultInfo: ResultInfo?
    enum CodingKeys: String, CodingKey { case result; case resultInfo = "result_info" }

    func value() throws -> T {
        guard let result else { throw SetupIssue("Cloudflare didn’t return the setup information KsDrop needs.") }
        return result
    }
}

struct CloudflareFailure: LocalizedError {
    let status: Int
    let codes: [Int]
    let action: String
    var errorDescription: String? {
        if status == 401 { return "Cloudflare sign-in expired. Connect again." }
        let details = codes.isEmpty ? "" : ", code \(codes.map(String.init).joined(separator: ", "))"
        if status == 403 { return "Cloudflare didn’t allow KsDrop to \(action) (HTTP 403\(details))." }
        return "Cloudflare couldn’t \(action) (HTTP \(status)\(details))."
    }
}

struct CloudflareHTTP: Sendable {
    private struct Reply: Decodable {
        struct ErrorCode: Decodable { let code: Int }
        let success: Bool
        let errors: [ErrorCode]?
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }
    static let direct: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()
    let session: URLSession
    init(session: URLSession? = nil) { self.session = session ?? Self.direct }

    func api(_ path: [String], method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
             token: String, action: String) async throws -> Data {
        guard path.allSatisfy({ !$0.isEmpty && !$0.contains(where: { "/\\?#%".contains($0) }) && $0 != "." && $0 != ".." }) else {
            throw SetupIssue("Cloudflare returned an invalid resource name.")
        }
        var url = URLComponents(string: "https://api.cloudflare.com/client/v4")!
        url.path += "/" + path.joined(separator: "/")
        if !query.isEmpty { url.queryItems = query }
        var request = URLRequest(url: url.url!)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        guard (200..<300).contains(status), reply?.success == true || status == 204 else {
            throw CloudflareFailure(status: status, codes: reply?.errors?.map(\.code) ?? [], action: action)
        }
        return status == 204 ? Data(#"{"result":{}}"#.utf8) : data
    }
}
