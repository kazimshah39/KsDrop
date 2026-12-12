import CryptoKit
import Foundation

/// Cloudflare management operations use the signed-in session. Uploads use
/// the separate bucket-only S3 key returned by setup.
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
        let enabled: Bool
        private let status: Status?
        var id: String { domain }
        // R2 can report a pending certificate while a valid zone certificate already serves the bucket.
        // The live HTTPS probe still has to pass before the connection is saved.
        var canVerify: Bool {
            enabled && status?.ownership == "active" && (status?.ssl == "active" || status?.ssl == "pending")
        }

        private struct Status: Decodable, Sendable {
            let ownership: String?
            let ssl: String?
        }
    }

    private let http: CloudflareHTTP
    private let managementToken: @Sendable (Bool) async throws -> String
    private let rejectManagementToken: @Sendable (String) async -> Void
    private let verifyPublicUpload: @Sendable (SavedR2Connection) async throws -> Void
    private let verifyRequests: @Sendable (SavedR2Connection, String, [String]) async throws -> FileRequestSetupChecks
    private let propagationDelays: [Duration]
    private static let itemWrite = "Workers R2 Storage Bucket Item Write"

    init(accessToken: String, session: URLSession? = nil,
         verifyPublicUpload: @escaping @Sendable (SavedR2Connection) async throws -> Void = { try await R2Uploader($0).verifyConnection() },
         verifyRequests: @escaping @Sendable (SavedR2Connection, String, [String]) async throws -> FileRequestSetupChecks = {
             try await R2Uploader($0).verifyFileRequests(origin: $1, additionalPublicHosts: $2)
         }, propagationDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(12)]) {
        self.init(managementToken: { _ in accessToken }, session: session, verifyPublicUpload: verifyPublicUpload,
                  verifyRequests: verifyRequests, propagationDelays: propagationDelays)
    }

    init(managementToken: @escaping @Sendable (Bool) async throws -> String,
         rejectManagementToken: @escaping @Sendable (String) async -> Void = { _ in },
         session: URLSession? = nil,
         verifyPublicUpload: @escaping @Sendable (SavedR2Connection) async throws -> Void = { try await R2Uploader($0).verifyConnection() },
         verifyRequests: @escaping @Sendable (SavedR2Connection, String, [String]) async throws -> FileRequestSetupChecks = {
             try await R2Uploader($0).verifyFileRequests(origin: $1, additionalPublicHosts: $2)
         }, propagationDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(12)]) {
        self.managementToken = managementToken
        self.rejectManagementToken = rejectManagementToken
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

    struct ManagedDomain: Decodable, Sendable {
        let enabled: Bool
        let domain: String?
        let bucketId: String?

        var publicHost: String? {
            guard enabled, let domain, R2Connection.isManagedHost(domain) else { return nil }
            return domain
        }
    }

    func managedDomain(account: Account, bucket: Bucket) async throws -> ManagedDomain {
        try await get(bucketPath(account: account, bucket: bucket) + ["domains", "managed"], action: "check the public r2.dev address")
    }

    func retention(for target: R2RetentionTarget) async throws -> R2RetentionPolicy {
        let account = Account(id: target.connection.accountID, name: "")
        let bucket = Bucket(name: target.bucket)
        let id: String?
        if let expected = target.intakeBucketID {
            let actual = try await requirePrivateBucket(account: account, bucket: bucket).id.lowercased()
            guard actual == expected else { throw SetupIssue("The private bucket was replaced. Recheck File Requests setup.") }
            id = actual
        } else {
            let route = try await managedDomain(account: account, bucket: bucket)
            let host = target.connection.domain.flatMap { URL(string: $0)?.host }
            let connected: Bool
            if target.connection.usesDevelopmentURL {
                connected = route.publicHost != nil && route.publicHost == host
            } else {
                connected = try await domains(account: account, bucket: bucket).contains { $0.canVerify && $0.domain == host }
            }
            guard connected else { throw SetupIssue("The public bucket address changed. Reconnect the bucket before editing retention.") }
            id = route.bucketId?.lowercased()
        }
        guard let id, Self.validID(id) else { throw SetupIssue("Cloudflare didn’t identify the bucket. Nothing was changed.") }
        let data = try await api(target.path, action: "read retention rules for \(target.bucket)")
        return try .init(response: data, bucketID: id, target: target)
    }

    func setRetention(_ selection: R2Retention, for target: R2RetentionTarget, reviewed: R2RetentionPolicy) async throws -> R2RetentionPolicy {
        let latest = try await retention(for: target)
        guard latest == reviewed else {
            throw SetupIssue("The bucket or its retention rules changed. Reopen Retention to review the latest settings.")
        }
        guard let body = try latest.body(for: selection) else { return latest }
        // This is a replace-all API without a documented conditional write.
        // Re-read before writing; never retry a write with an uncertain result.
        try Task.checkCancellation()
        do {
            _ = try await api(target.path, method: "PUT", body: body, action: "save retention rules for \(target.bucket)")
        } catch let error as CloudflareFailure where [400, 401, 403, 404].contains(error.status) {
            throw error
        } catch {
            throw SetupIssue("Couldn’t confirm the retention change. Reopen Retention to check the saved rules before trying again.")
        }
        do {
            let saved = try await retention(for: target)
            if saved.bucketID == reviewed.bucketID, try saved.matches(body: body, target: target) { return saved }
        } catch { /* A successful PUT must still be verified by readback. */ }
        throw SetupIssue("Cloudflare received the change, but KsDrop couldn’t verify it. Reopen Retention to check the current rules.")
    }

    static func publicName(_ account: String) -> String { "ksdrop-public-\(account.lowercased())" }

    /// Create an empty public bucket, or recover one with the exact ownership record.
    func provisionManagedSharing(account: Account, existing: SavedR2Connection?,
                                 commit: @MainActor @Sendable (SavedR2Connection) throws -> Void) async throws {
        let destination = try await prepareManagedSharing(account: account, bucket: .init(name: Self.publicName(account.id)))
        try await withVerifiedUpload(account: account, bucket: destination.bucket, host: destination.host, existing: existing,
                                     retryDelivery: true) { saved in
            let route = try await managedDomain(account: account, bucket: destination.bucket)
            guard route.bucketId?.lowercased() == destination.id, route.publicHost == destination.host else {
                throw SetupIssue("The public bucket or its address changed during setup. Try again.")
            }
            try Task.checkCancellation()
            try await commit(saved)
        }
    }

    /// Kept separate so cloud QA can use a disposable name without minting an S3 key.
    func prepareManagedSharing(account: Account, bucket: Bucket) async throws -> (bucket: Bucket, host: String, id: String) {
        guard Self.validID(account.id), bucket.name.wholeMatch(of: #/[a-z0-9][a-z0-9-]{1,61}[a-z0-9]/#) != nil else {
            throw SetupIssue("Cloudflare returned an invalid account or bucket name.")
        }
        let path = bucketPath(account: account, bucket: bucket)
        var createdHere = false
        do {
            let found: Bucket = try await get(path, action: "find the public bucket")
            guard found.name == bucket.name else { throw SetupIssue("Cloudflare returned an unexpected public bucket.") }
        } catch let error as CloudflareFailure where error.status == 404 && error.codes.contains(10006) {
            do {
                let created: Bucket = try await mutate(Array(path.dropLast()), method: "POST", body: ["name": bucket.name], action: "create public bucket \(bucket.name)")
                guard created.name == bucket.name else { throw SetupIssue("Cloudflare didn’t confirm the new public bucket.") }
                createdHere = true
            } catch let conflict as CloudflareFailure where conflict.status == 409 && conflict.codes.contains(10004) {
                // A concurrent creator must leave the exact record before we can recover it.
            }
        }
        let managed = try await managedDomain(account: account, bucket: bucket)
        guard let id = managed.bucketId?.lowercased(), Self.validID(id) else {
            throw SetupIssue("Cloudflare didn’t identify the public bucket. No public access was changed.")
        }
        let cors = path + ["cors"]
        let ruleID = Self.publicRuleID(account: account.id, bucket: bucket.name, id: id)
        let state = try await corsRules(cors)
        let rules = try Self.decodeCORS(state)
        func hasRecord(_ rules: [[String: Any]]) -> Bool {
            rules.contains { rule in
                let allowed = rule["allowed"] as? [String: Any]
                return rule["id"] as? String == ruleID && allowed?["origins"] as? [String] == ["https://ksdrop.invalid"]
                    && allowed?["methods"] as? [String] == ["GET"]
            }
        }
        if !createdHere {
            guard hasRecord(rules) else {
                throw SetupIssue("\(bucket.name) already exists and wasn’t verified as a KsDrop bucket. Use Existing Bucket to choose an already public address.")
            }
            guard let host = managed.publicHost else {
                throw SetupIssue("The KsDrop bucket’s public address is off. Enable it in Cloudflare, or use another existing public bucket.")
            }
            return (bucket, host, id)
        }
        // Write only on a new bucket. The reserved .invalid origin adds no usable browser access.
        // Keep the bucket and record if setup is interrupted; never delete a possibly used bucket.
        if !hasRecord(rules) {
            guard !rules.contains(where: { $0["id"] as? String == ruleID }),
                  try await Self.corsSnapshot(corsRules(cors)) == Self.corsSnapshot(state) else {
                throw SetupIssue("The new bucket’s rules changed during setup. No public access was changed.")
            }
            let record: [String: Any] = ["id": ruleID, "allowed": ["origins": ["https://ksdrop.invalid"], "methods": ["GET"]]]
            let body = try JSONSerialization.data(withJSONObject: ["rules": rules + [record]], options: .sortedKeys)
            try Task.checkCancellation()
            let _: CloudflareEnvelope<EmptyResult> = try await call(cors, method: "PUT", body: body, action: "record the new KsDrop public bucket")
            guard hasRecord(try Self.decodeCORS(await corsRules(cors))) else {
                throw SetupIssue("Cloudflare didn’t confirm the new bucket record. No public access was changed.")
            }
        }
        let latest = try await managedDomain(account: account, bucket: bucket)
        guard latest.bucketId?.lowercased() == id else {
            throw SetupIssue("The public bucket was replaced during setup. No public access was changed.")
        }
        if let host = latest.publicHost { return (bucket, host, id) }
        try Task.checkCancellation()
        let enabled: ManagedDomain = try await mutate(path + ["domains", "managed"], method: "PUT", body: ["enabled": true], action: "enable the new bucket’s public address")
        guard enabled.bucketId?.lowercased() == id, let host = enabled.publicHost else {
            throw SetupIssue("Cloudflare didn’t confirm the new public address. Check the bucket in R2 and try again.")
        }
        return (bucket, host, id)
    }

    private static func publicRuleID(account: String, bucket: String, id: String) -> String {
        let identity = "\(account.lowercased())/\(bucket)/\(id)"
        let hash = SHA256.hash(data: Data(identity.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "ksdrop-public-v1-\(hash)"
    }

    /// Connect a public address already enabled on R2. Never change access, firewall or CORS settings here.
    func provisionSharing(account: Account, bucket: Bucket, host: String, existing: SavedR2Connection?,
                          commit: @MainActor @Sendable (SavedR2Connection) throws -> Void) async throws {
        let isEnabled: Bool
        if R2Connection.isManagedHost(host) {
            isEnabled = try await managedDomain(account: account, bucket: bucket).publicHost == host
        } else {
            isEnabled = try await domains(account: account, bucket: bucket).contains { $0.canVerify && $0.domain == host }
        }
        guard isEnabled else { throw SetupIssue("This public address is no longer available on the bucket. Connect again to choose another.") }
        try await withVerifiedUpload(account: account, bucket: bucket, host: host, existing: existing, finish: commit)
    }

    /// Reuse saved storage, or recover the exact managed name using its bucket-ID-bound CORS record.
    func provisionPrivateIntake(account: Account, existing: SavedR2Connection?, origin: String,
                                commit: @MainActor @Sendable (SavedR2Connection) async throws -> Void) async throws {
        guard Self.validID(account.id) else { throw SetupIssue("Cloudflare returned an invalid account.") }
        if let connection = existing?.connection, connection.accountID != account.id || connection.domain != nil {
            throw SetupIssue("The saved intake bucket doesn’t match this Cloudflare account.")
        }
        let bucket = Bucket(name: existing?.connection.bucket ?? Self.intakeName(account.id))
        let path = bucketPath(account: account, bucket: bucket)
        var createdHere = false
        var recorded = false
        var issued: IssuedKey?
        do {
            if existing == nil {
                do {
                    let found: Bucket = try await get(path, action: "find the File Requests bucket")
                    guard found.name == bucket.name else { throw SetupIssue("Cloudflare returned an unexpected intake bucket.") }
                } catch let error as CloudflareFailure where error.status == 404 && error.codes.contains(10006) {
                    do {
                        let created: Bucket = try await mutate(Array(path.dropLast()), method: "POST", body: ["name": bucket.name],
                                                               action: "create private intake bucket \(bucket.name)")
                        guard created.name == bucket.name else { throw SetupIssue("Cloudflare didn’t confirm the new intake bucket.") }
                        createdHere = true
                    } catch let conflict as CloudflareFailure where conflict.status == 409 && conflict.codes.contains(10004) {
                        // Another setup may have won the race. Only reuse it if it has the exact ownership record.
                    }
                }
            }
            let routes = try await requirePrivateBucket(account: account, bucket: bucket)
            let ruleID = Self.intakeRuleID(account: account.id, bucket: bucket.name, bucketID: routes.id)
            if let expected = existing?.intakeBucketID, expected != routes.id {
                throw SetupIssue("The saved File Requests bucket was replaced. KsDrop left it unchanged.")
            }
            let state = try await corsRules(path + ["cors"])
            let rules = try Self.decodeCORS(state)
            let hasRecord = rules.contains { $0["id"] as? String == ruleID }
            guard hasRecord || createdHere || existing?.intakeBucketID == routes.id else {
                throw SetupIssue("KsDrop couldn’t verify that it created intake bucket \(bucket.name). No existing settings were changed.")
            }
            // Once the record is written, leave the bucket for the next attempt, even if setup is cancelled.
            // If the write response is lost, do not delete a bucket another Mac could already be using.
            recorded = true
            try await ensureCORS(path: path, origin: origin, ruleID: ruleID, snapshot: state)
            if let existing {
                let reusable: Bool
                do {
                    try await verifyGuestSetup(existing, origin: origin, hosts: routes.hosts)
                    reusable = true
                } catch where [401, 403].contains(R2Issue.statusCode(error) ?? 0) {
                    // Only a failure of the private key check can justify issuing a new key.
                    reusable = false
                }
                if reusable {
                    try await finishIntake(existing, account: account, bucket: bucket, bucketID: routes.id, commit: commit)
                    return
                }
            }
            let key = try await issueKey(account: account, bucket: bucket)
            issued = key
            let connection = try R2Connection(accountID: account.id, bucket: bucket.name, domain: nil, accessKeyID: key.id)
            let saved = SavedR2Connection(connection: connection, secret: key.secret, provisionedByKsDrop: true, intakeBucketID: routes.id)
            try await verifyGuestSetup(saved, origin: origin, hosts: routes.hosts, newlyIssued: true)
            try await finishIntake(saved, account: account, bucket: bucket, bucketID: routes.id, commit: commit)
        } catch {
            let unusedKey = issued
            let deleteUnmarkedBucket = createdHere && !recorded
            let cleanup = await Task.detached {
                var failed: [String] = []
                if let unusedKey {
                    do { try await revokeKey(unusedKey.id, account: account) }
                    catch { failed.append("unused upload key") }
                }
                if deleteUnmarkedBucket {
                    do {
                        let _: CloudflareEnvelope<EmptyResult> = try await call(path, method: "DELETE", action: "remove the unused intake bucket")
                    } catch { failed.append("bucket") }
                }
                return failed
            }.value
            if !cleanup.isEmpty {
                throw SetupIssue("\(error.localizedDescription) Cloudflare couldn’t clean up the \(cleanup.joined(separator: " and ")) for \(bucket.name).")
            }
            throw error
        }
    }

    private func finishIntake(_ saved: SavedR2Connection, account: Account, bucket: Bucket, bucketID: String,
                              commit: @MainActor @Sendable (SavedR2Connection) async throws -> Void) async throws {
        let latest = try await requirePrivateBucket(account: account, bucket: bucket)
        let rules = try Self.decodeCORS(await corsRules(bucketPath(account: account, bucket: bucket) + ["cors"]))
        let ruleID = Self.intakeRuleID(account: account.id, bucket: bucket.name, bucketID: bucketID)
        guard latest.id == bucketID, rules.contains(where: { $0["id"] as? String == ruleID }) else {
            throw SetupIssue("The File Requests bucket changed during setup. Try again.")
        }
        try Task.checkCancellation()
        try await commit(.init(connection: saved.connection, secret: saved.secret, provisionedByKsDrop: true, intakeBucketID: bucketID))
    }

    static func intakeName(_ account: String) -> String { "ksdrop-incoming-\(account.lowercased())" }

    private static func intakeRuleID(account: String, bucket: String, bucketID: String) -> String {
        let identity = "\(account.lowercased())/\(bucket)/\(bucketID.lowercased())"
        let digest = SHA256.hash(data: Data(identity.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "ksdrop-intake-v1-\(digest)"
    }

    private func requirePrivateBucket(account: Account, bucket: Bucket) async throws -> (id: String, hosts: [String]) {
        async let custom = domains(account: account, bucket: bucket)
        async let managed = managedDomain(account: account, bucket: bucket)
        let (attached, development) = try await (custom, managed)
        guard !development.enabled, !attached.contains(where: \.enabled) else {
            throw SetupIssue("The File Requests bucket has public access. Turn it off for that bucket, then try again.")
        }
        guard let id = development.bucketId, Self.validID(id) else { throw SetupIssue("Cloudflare didn’t identify the intake bucket.") }
        return (id, [development.domain].compactMap { $0 }.filter(R2Connection.isManagedHost))
    }

    private func withVerifiedUpload(account: Account, bucket: Bucket, host: String, existing: SavedR2Connection?,
                                    retryDelivery: Bool = false, finish: @Sendable (SavedR2Connection) async throws -> Void) async throws {
        let existingMatches = existing?.provisionedByKsDrop == true && existing?.connection.accountID == account.id && existing?.connection.bucket == bucket.name
        var newKey: IssuedKey?
        func record(_ key: IssuedKey) throws -> SavedR2Connection {
            let connection = try R2Connection(accountID: account.id, bucket: bucket.name, domain: host, accessKeyID: key.id)
            return .init(connection: connection, secret: key.secret, provisionedByKsDrop: true)
        }
        do {
            var verified: SavedR2Connection?
            if existingMatches, let existing {
                let saved = try record(.init(id: existing.connection.accessKeyID, secret: existing.secret))
                do {
                    try await verifyUploadKey(saved, newlyIssued: false, retryDelivery: retryDelivery)
                    verified = saved
                } catch where retryDelivery && [401, 403].contains(R2Issue.statusCode(error) ?? 0) {
                    // Recover with a fresh key without revoking a key used by another Mac.
                }
            }
            if verified == nil {
                let key = try await issueKey(account: account, bucket: bucket)
                newKey = key
                let saved = try record(key)
                try await verifyUploadKey(saved, newlyIssued: true, retryDelivery: retryDelivery)
                verified = saved
            }
            guard let saved = verified else { throw SetupIssue("Couldn’t verify the R2 upload connection.") }
            try Task.checkCancellation()
            // Do not revoke a previously used key: other Macs may still use it.
            try await finish(saved)
        } catch {
            if let newKey {
                // Still attempt cleanup when the user cancels the setup task.
                do {
                    try await Task.detached { try await revokeKey(newKey.id, account: account) }.value
                } catch let cleanup {
                    throw SetupIssue("\(error.localizedDescription) Cloudflare couldn’t remove the unused KsDrop upload key for \(bucket.name): \(cleanup.localizedDescription)")
                }
            }
            throw error
        }
    }

    private func verifyUploadKey(_ saved: SavedR2Connection, newlyIssued: Bool, retryDelivery: Bool) async throws {
        // Token and managed address changes can take a few seconds to reach R2's serving edge.
        for delay in (newlyIssued || retryDelivery ? propagationDelays : []) {
            do { return try await verifyPublicUpload(saved) }
            catch {
                if newlyIssued && [401, 403].contains(R2Issue.statusCode(error) ?? 0) {
                    try await Task.sleep(for: delay)
                } else if retryDelivery, case .publicDomain? = error as? R2Issue {
                    try await Task.sleep(for: delay)
                } else { throw error }
            }
        }
        try await verifyPublicUpload(saved)
    }

    private func verifyGuestSetup(_ saved: SavedR2Connection, origin: String, hosts: [String], newlyIssued: Bool = false) async throws {
        // Test again while freshly written Cloudflare rules reach the public edge. Never enable requests on a failed probe.
        var failure: String?
        let delays = [.zero] + propagationDelays
        for (index, delay) in delays.enumerated() {
            if delay > .zero { try await Task.sleep(for: delay) }
            let checks: FileRequestSetupChecks
            do { checks = try await verifyRequests(saved, origin, hosts) }
            catch where newlyIssued && index < delays.count - 1 && [401, 403].contains(R2Issue.statusCode(error) ?? 0) { continue }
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

    private func ensureCORS(path: [String], origin: String, ruleID: String, snapshot current: Data) async throws {
        let cors = path + ["cors"]
        let required = ["content-type", "if-none-match", "content-disposition"]
        let rule: [String: Any] = ["id": ruleID, "allowed": ["origins": [origin], "methods": ["PUT"], "headers": required], "maxAgeSeconds": 3600]
        // Preserve unknown Cloudflare fields instead of decoding and re-encoding a smaller schema.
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
        let id = rule["id"] as? String
        if firstMatch?["id"] as? String == id,
           let allow = firstMatch?["allowed"] as? [String: [String]], allow["origins"] == [origin],
           Set(headers).isSubset(of: Set((allow["headers"] ?? []).map { $0.lowercased() })) { return nil }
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
        do { return try await api(path, action: "read the CORS policy") }
        catch let error as CloudflareFailure where error.status == 404 && error.codes.contains(10059) {
            return Data(#"{"result":{"rules":[]}}"#.utf8)
        }
    }

    private func bucketPath(account: Account, bucket: Bucket) -> [String] { ["accounts", account.id, "r2", "buckets", bucket.name] }
    static func validID(_ id: String?) -> Bool { id?.wholeMatch(of: #/[a-fA-F0-9]{32}/#) != nil }

    private func api(_ path: [String], method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil, action: String) async throws -> Data {
        let token = try await managementToken(method == "GET")
        do { return try await http.api(path, method: method, query: query, body: body, token: token, action: action) }
        catch let failure as CloudflareFailure where failure.status == 401 {
            await rejectManagementToken(token)
            // Never replay a Cloudflare write, including when sign-in expires or is revoked.
            guard method == "GET" else { throw failure }
            let refreshed = try await managementToken(true)
            guard refreshed != token else { throw failure }
            do { return try await http.api(path, method: method, query: query, token: refreshed, action: action) }
            catch let failed as CloudflareFailure where failed.status == 401 {
                await rejectManagementToken(refreshed)
                throw failed
            }
        }
    }

    private func call<T: Decodable>(_ path: [String], method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
                                    action: String) async throws -> CloudflareEnvelope<T> {
        let data = try await api(path, method: method, query: query, body: body, action: action)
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
