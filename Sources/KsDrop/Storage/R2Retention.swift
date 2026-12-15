import CryptoKit
import Foundation

/// The only two retention targets exposed by KsDrop. Public uploads share the
/// bucket root with other objects; there is no prefix that matches only KsDrop files.
struct R2RetentionTarget: Equatable, Sendable {
    let connection: R2Connection
    let intakeBucketID: String?

    var isPrivate: Bool { intakeBucketID != nil }
    var prefix: String { isPrivate ? FileRequest.prefix : "" }
    var bucket: String { connection.bucket }
    var path: [String] { ["accounts", connection.accountID, "r2", "buckets", bucket, "lifecycle"] }
    var summaryKey: String { "\(connection.accountID)/\(bucket)/\(intakeBucketID ?? "public")" }

    init(public connection: R2Connection) {
        self.connection = connection
        intakeBucketID = nil
    }

    init?(intake: PrivateIntake) {
        guard intake.verified, intake.storage.connection.domain == nil,
              let id = intake.storage.intakeBucketID, CloudflareSetup.validID(id) else { return nil }
        connection = intake.storage.connection
        intakeBucketID = id.lowercased()
    }

    func ruleID(for bucketID: String) -> String {
        let identity = "\(connection.accountID)/\(bucket)/\(bucketID)/\(prefix)"
        let digest = SHA256.hash(data: Data(identity.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "ksdrop-retention-v1-\(digest)"
    }
}

enum R2Retention: Int, Sendable, Codable, CaseIterable {
    case none = 0, seven = 7, thirty = 30, ninety = 90

    var label: String { self == .none ? "No KsDrop rule" : "Delete after \(rawValue) days" }
}

/// A last-checked display value, not an authorization or a live policy.
struct R2RetentionSummary: Codable, Equatable, Sendable {
    let selection: R2Retention
    let otherDeletionRules: Bool
    let checkedAt: Date

    init(policy: R2RetentionPolicy, checkedAt: Date = .now) {
        selection = policy.selection
        otherDeletionRules = policy.otherDeletionRules
        self.checkedAt = checkedAt
    }
}

@MainActor
struct R2RetentionSummaries {
    private static let key = "r2RetentionSummaries" // gitleaks:allow (UserDefaults key, not a credential)
    private let defaults: UserDefaults
    private var values: [String: R2RetentionSummary]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        values = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: R2RetentionSummary].self, from: $0) } ?? [:]
    }

    subscript(target: R2RetentionTarget) -> R2RetentionSummary? {
        get { values[target.summaryKey] }
        set {
            values[target.summaryKey] = newValue
            if let data = try? JSONEncoder().encode(values) { defaults.set(data, forKey: Self.key) }
        }
    }
}

/// Store complete rules as canonical JSON so unrelated fields are not lost
/// when Cloudflare's replace-all lifecycle API is called.
struct R2RetentionPolicy: Equatable, Sendable {
    let bucketID: String
    let selection: R2Retention
    let otherDeletionRules: Bool
    let deletesRequestPage: Bool
    let deletesRequestAgent: Bool
    let canExpireActiveRequestRecords: Bool
    var endangersRequestLinks: Bool { deletesRequestPage || canExpireActiveRequestRecords }
    private let id: String
    private let prefix: String
    private let rules: [Data]

    init(response: Data, bucketID: String, target: R2RetentionTarget) throws {
        guard let envelope = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let result = envelope["result"] as? [String: Any],
              let raw = result["rules"] as? [[String: Any]] else {
            throw SetupIssue("Cloudflare didn’t return the bucket’s retention rules. Nothing was changed.")
        }
        let ids = raw.compactMap { $0["id"] as? String }
        guard ids.count == raw.count, Set(ids).count == ids.count else {
            throw SetupIssue("The bucket has unexpected retention rules. Review them in Cloudflare first.")
        }
        self.bucketID = bucketID
        let ruleID = target.ruleID(for: bucketID)
        id = ruleID
        prefix = target.prefix
        rules = try raw.map(Self.canonical)
        if let index = ids.firstIndex(of: ruleID) {
            let savedRule = rules[index]
            guard let saved = R2Retention.allCases.first(where: {
                $0 != .none && (try? Self.canonical(Self.rule(id: ruleID, prefix: target.prefix, selection: $0))) == savedRule
            }) else {
                throw SetupIssue("The KsDrop rule was changed outside the app. Review or remove it in Cloudflare first.")
            }
            selection = saved
        } else { selection = .none }
        func deletesAsset(_ key: String) -> Bool {
            !target.isPrivate && raw.contains { rule in
                guard rule["enabled"] as? Bool == true, let deletion = rule["deleteObjectsTransition"], !(deletion is NSNull) else { return false }
                let prefix = (rule["conditions"] as? [String: Any])?["prefix"] as? String ?? ""
                return key.hasPrefix(prefix)
            }
        }
        deletesRequestPage = deletesAsset(RequestPage.key)
        deletesRequestAgent = deletesAsset(FileRequestAgent.key)
        // Record cleanup is safe when an age rule cannot run before the longest request expires.
        // Unknown or fixed-date rules may remove a newly issued record immediately.
        canExpireActiveRequestRecords = !target.isPrivate && raw.contains { rule in
            guard rule["enabled"] as? Bool == true, let deletion = rule["deleteObjectsTransition"], !(deletion is NSNull) else { return false }
            let prefix = (rule["conditions"] as? [String: Any])?["prefix"] as? String ?? ""
            let records = EncryptedRequestLink.recordPrefix
            guard records.hasPrefix(prefix) || prefix.hasPrefix(records) else { return false }
            let condition = (deletion as? [String: Any])?["condition"] as? [String: Any]
            if condition?["type"] as? String == "Age", let age = condition?["maxAge"] as? Int {
                return age < (FileRequest.durations.max() ?? 86_400)
            }
            return true
        }
        otherDeletionRules = raw.contains { rule in
            guard rule["id"] as? String != ruleID, rule["enabled"] as? Bool == true,
                  rule["deleteObjectsTransition"] != nil else { return false }
            let other = (rule["conditions"] as? [String: Any])?["prefix"] as? String ?? ""
            return target.prefix.hasPrefix(other) || other.hasPrefix(target.prefix)
        }
    }

    func body(for selection: R2Retention) throws -> Data? {
        guard selection != self.selection else { return nil }
        var proposed: [[String: Any]] = []
        var replaced = false
        for rule in rules {
            guard let object = try JSONSerialization.jsonObject(with: rule) as? [String: Any] else {
                throw SetupIssue("Couldn’t preserve the bucket’s existing rules.")
            }
            if object["id"] as? String == id {
                replaced = true
                if selection != .none { proposed.append(Self.rule(id: id, prefix: prefix, selection: selection)) }
            } else { proposed.append(object) }
        }
        if !replaced, selection != .none { proposed.append(Self.rule(id: id, prefix: prefix, selection: selection)) }
        guard proposed.count <= 1_000 else { throw SetupIssue("This bucket already has the maximum number of rules.") }
        return try Self.canonical(["rules": proposed])
    }

    func matches(body: Data, target: R2RetentionTarget) throws -> Bool {
        let proposed = try Self(response: Data(#"{"result":"#.utf8) + body + Data("}".utf8), bucketID: bucketID, target: target)
        // Cloudflare may return equivalent rules in a different order.
        return Set(proposed.rules) == Set(rules)
    }

    private static func rule(id: String, prefix: String, selection: R2Retention) -> [String: Any] {
        ["id": id, "enabled": true, "conditions": ["prefix": prefix],
         "deleteObjectsTransition": ["condition": ["type": "Age", "maxAge": selection.rawValue * 86_400]]]
    }

    private static func canonical(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
    }
}
