import Foundation
import Synchronization
import XCTest
@testable import KsDrop

final class R2RetentionTests: XCTestCase {
    private static let account = String(repeating: "a", count: 32)
    private static let bucketID = String(repeating: "b", count: 32)
    fileprivate static let existing = #"{"id":"user-rule","enabled":true,"conditions":{"prefix":"other/"},"deleteObjectsTransition":{"condition":{"type":"Date","date":"2029-01-01T00:00:00Z"}},"abortMultipartUploadsTransition":{"condition":{"type":"Age","maxAge":604800}}}"#

    private func target(privateIntake: Bool = false) throws -> R2RetentionTarget {
        let connection = try R2Connection(accountID: Self.account, bucket: privateIntake ? "private-fixture" : "public-fixture",
                                          domain: privateIntake ? nil : "pub-0123456789abcdef0123456789abcdef.r2.dev", accessKeyID: "test-key")
        if privateIntake {
            return try XCTUnwrap(.init(intake: .init(storage: .init(connection: connection, secret: "fixture", intakeBucketID: Self.bucketID), verified: true)))
        }
        return .init(public: connection)
    }

    func testPublicRulePreservesOtherRulesAndRemovalDoesNotDisableThem() throws {
        let target = try target()
        let initial = try policy(Self.existing, target)
        XCTAssertEqual(initial.selection, .none)
        XCTAssertTrue(initial.otherDeletionRules)
        XCTAssertNil(try initial.body(for: .none))
        let added = try rules(in: XCTUnwrap(initial.body(for: .seven)))
        XCTAssertEqual(added.count, 2)
        XCTAssertEqual(added[0] as NSDictionary, try json(Self.existing) as NSDictionary)
        XCTAssertEqual((added[1]["conditions"] as? [String: String])?["prefix"], "")
        XCTAssertTrue(String(decoding: try JSONSerialization.data(withJSONObject: added[1]), as: UTF8.self).contains("604800"))
        let saved = try policy(added.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: ","), target)
        XCTAssertEqual(saved.selection, .seven)
        let removed = try rules(in: XCTUnwrap(saved.body(for: .none)))
        XCTAssertEqual(removed as NSArray, [try json(Self.existing)] as NSArray)
    }

    func testSenderPageRetentionMatchesEnabledDeletionPrefixesOnly() throws {
        let publicTarget = try target()
        for prefix in ["", "send", RequestPage.key, RequestPage.key + "/", "_ksdrop-send-", FileRequestAgent.key, "uploads/"] {
            let rule = Self.existing.replacingOccurrences(of: "other/", with: prefix)
            let result = try policy(rule, publicTarget)
            XCTAssertEqual(result.deletesRequestPage, RequestPage.key.hasPrefix(prefix))
            XCTAssertEqual(result.deletesRequestAgent, FileRequestAgent.key.hasPrefix(prefix))
            if prefix == FileRequestAgent.key { XCTAssertFalse(result.endangersRequestLinks) }
            let disabled = try policy(rule.replacingOccurrences(of: "true", with: "false"), publicTarget)
            XCTAssertFalse(disabled.deletesRequestPage || disabled.deletesRequestAgent)
            let privatePolicy = try policy(rule, target(privateIntake: true))
            XCTAssertFalse(privatePolicy.deletesRequestPage || privatePolicy.deletesRequestAgent)
        }
        let abortOnly = #"{"id":"abort","enabled":true,"conditions":{"prefix":""},"deleteObjectsTransition":null,"abortMultipartUploadsTransition":{"condition":{"type":"Age","maxAge":604800}}}"#
        XCTAssertFalse(try policy(abortOnly, publicTarget).deletesRequestPage)
    }

    func testRequestRecordCleanupMustLeaveEnoughTimeForActiveRequests() throws {
        let target = try target()
        let records = EncryptedRequestLink.recordPrefix
        let recordRule = Self.existing.replacingOccurrences(of: "other/", with: records)
        XCTAssertTrue(try policy(recordRule, target).canExpireActiveRequestRecords)
        XCTAssertFalse(try policy(recordRule, target).deletesRequestPage)
        XCTAssertTrue(try policy(recordRule.replacingOccurrences(of: records, with: records + "A"), target).endangersRequestLinks)
        for (age, unsafe) in [(3_600, true), (86_400, false), (172_800, false)] {
            let ageRule = recordRule.replacingOccurrences(of: #""type":"Date","date":"2029-01-01T00:00:00Z""#,
                                                        with: #""type":"Age","maxAge":\#(age)"#)
            XCTAssertEqual(try policy(ageRule, target).endangersRequestLinks, unsafe)
        }
    }

    func testPrivateRuleMatchesOnlyReceivedFilesAndRejectsChangedManagedRule() throws {
        let target = try target(privateIntake: true)
        let policy = try policy(Self.existing, target)
        XCTAssertFalse(policy.otherDeletionRules)
        let added = try rules(in: XCTUnwrap(policy.body(for: .thirty)))
        let rule = added[1]
        XCTAssertEqual((rule["conditions"] as? [String: String])?["prefix"], FileRequest.prefix)
        let transition = rule["deleteObjectsTransition"] as? [String: [String: Any]]
        XCTAssertEqual(transition?["condition"]?["maxAge"] as? Int, 2_592_000)
        let collision = #"{"id":"\#(target.ruleID(for: Self.bucketID))","enabled":true,"conditions":{"prefix":""},"deleteObjectsTransition":{"condition":{"type":"Age","maxAge":2592000}}}"#
        XCTAssertThrowsError(try self.policy(collision, target))
        XCTAssertThrowsError(try self.policy(Self.existing + "," + Self.existing, target))
    }

    func testWritesOnlyReviewedBucketAndVerifiesReadback() async throws {
        let target = try target()
        let state = RetentionFixture()
        let session = state.session()
        defer { session.finishTasksAndInvalidate() }
        let setup = CloudflareSetup(accessToken: "fixture", session: session)
        let review = try await setup.retention(for: target)
        let saved = try await setup.setRetention(.ninety, for: target, reviewed: review)
        XCTAssertEqual(saved.selection, .ninety)
        let calls = state.requests.withLock { $0 }
        XCTAssertEqual(calls.filter { $0.method == "PUT" }.map(\.path), ["/client/v4/" + target.path.joined(separator: "/")])
        XCTAssertEqual(calls.last?.method, "GET")
        XCTAssertTrue(calls.allSatisfy { $0.path.contains("/buckets/\(target.bucket)/") })
    }

    func testDoesNotWriteIfPolicyOrPrivateBucketIdentityChanged() async throws {
        let target = try target(privateIntake: true)
        let state = RetentionFixture()
        let session = state.session()
        defer { session.finishTasksAndInvalidate() }
        let setup = CloudflareSetup(accessToken: "fixture", session: session)
        let review = try await setup.retention(for: target)
        state.policy.withLock { $0 = #"{"rules":[]}"# }
        do { _ = try await setup.setRetention(.seven, for: target, reviewed: review); XCTFail("Expected concurrent edit to stop the write") }
        catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        state.identity.withLock { $0 = String(repeating: "c", count: 32) }
        do { _ = try await setup.setRetention(.seven, for: target, reviewed: review); XCTFail("Expected replaced bucket to stop the write") }
        catch { XCTAssertTrue(error.localizedDescription.contains("replaced")) }
        XCTAssertTrue(state.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
    }

    @MainActor func testLastCheckedSummaryPersistsAndStaysScopedToItsBucket() throws {
        let suite = "KsDropRetention-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let publicTarget = try target()
        let privateTarget = try target(privateIntake: true)
        let original = try policy(Self.existing, publicTarget)
        let rule = try XCTUnwrap(original.body(for: .thirty))
        let response = Data(#"{"result":"#.utf8) + rule + Data("}".utf8)
        let saved = try R2RetentionPolicy(response: response, bucketID: Self.bucketID, target: publicTarget)
        let checkedAt = Date(timeIntervalSince1970: 1_796_792_000)
        var summaries = R2RetentionSummaries(defaults: defaults)
        summaries[publicTarget] = .init(policy: saved, checkedAt: checkedAt)
        var reloaded = R2RetentionSummaries(defaults: defaults)
        XCTAssertEqual(reloaded[publicTarget]?.selection, .thirty)
        XCTAssertEqual(reloaded[publicTarget]?.checkedAt, checkedAt)
        XCTAssertEqual(reloaded[publicTarget]?.otherDeletionRules, true)
        XCTAssertNil(reloaded[privateTarget])
        reloaded[publicTarget] = nil
        XCTAssertNil(R2RetentionSummaries(defaults: defaults)[publicTarget])
    }

    func testLiveRulesOnDisposableBuckets() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["KSDROP_RETENTION_LIVE"] == "1" else { throw XCTSkip("No disposable retention buckets configured.") }
        func fixture(_ key: String) throws -> String { try XCTUnwrap(env["KSDROP_RETENTION_" + key]) }
        let account = try fixture("ACCOUNT")
        let token = try fixture("TOKEN")
        let publicBucket = try fixture("PUBLIC_BUCKET")
        let privateBucket = try fixture("PRIVATE_BUCKET")
        guard publicBucket.hasPrefix("ksdrop-retention-qa-"), privateBucket.hasPrefix("ksdrop-retention-qa-"),
              publicBucket != privateBucket else { throw SetupIssue("Retention QA requires two disposable buckets.") }
        let publicConnection = try R2Connection(accountID: account, bucket: publicBucket, domain: fixture("ORIGIN"), accessKeyID: "unused-key")
        let privateConnection = try R2Connection(accountID: account, bucket: privateBucket, domain: nil, accessKeyID: "unused-key")
        let privateStorage = try SavedR2Connection(connection: privateConnection, secret: "unused", intakeBucketID: fixture("INTAKE_ID"))
        let privateTarget = try XCTUnwrap(R2RetentionTarget(intake: .init(storage: privateStorage, verified: true)))
        let setup = CloudflareSetup(accessToken: token)
        for target in [R2RetentionTarget(public: publicConnection), privateTarget] {
            let initial = try await setup.retention(for: target)
            XCTAssertEqual(initial.selection, .none)
            let added = try await setup.setRetention(.seven, for: target, reviewed: initial)
            XCTAssertEqual(added.selection, .seven)
            let changed = try await setup.setRetention(.thirty, for: target, reviewed: added)
            XCTAssertEqual(changed.selection, .thirty)
            let restored = try await setup.setRetention(.none, for: target, reviewed: changed)
            XCTAssertEqual(restored, initial)
        }
    }

    private func policy(_ rules: String, _ target: R2RetentionTarget) throws -> R2RetentionPolicy {
        try .init(response: Data(#"{"result":{"rules":[\#(rules)]}}"#.utf8), bucketID: Self.bucketID, target: target)
    }

    private func json(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func rules(in data: Data) throws -> [[String: Any]] {
        try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["rules"] as? [[String: Any]])
    }
}

private final class RetentionFixture: Sendable {
    struct Entry: Sendable { let method: String; let path: String }
    let requests = Mutex<[Entry]>([])
    let policy = Mutex(#"{"rules":[\#(R2RetentionTests.existing)]}"#)
    let identity = Mutex(String(repeating: "b", count: 32))

    func session() -> URLSession {
        let id = UUID().uuidString
        RetentionProtocol.fixtures.withLock { $0[id] = self }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RetentionProtocol.self]
        config.httpAdditionalHeaders = ["X-Retention-Fixture": id]
        return URLSession(configuration: config, delegate: RetentionFixtureCleanup(id: id), delegateQueue: nil)
    }

    func answer(_ request: URLRequest) -> (Int, String) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        requests.withLock { $0.append(.init(method: method, path: path)) }
        let result: String
        if path.hasSuffix("/domains/managed") {
            let publicBucket = path.contains("/public-fixture/")
            result = #"{"enabled":\#(publicBucket),"domain":"pub-0123456789abcdef0123456789abcdef.r2.dev","bucketId":"\#(identity.withLock { $0 })"}"#
        } else if path.hasSuffix("/domains/custom") {
            result = #"{"domains":[]}"#
        } else if path.hasSuffix("/lifecycle") {
            if method == "PUT" {
                var data = request.httpBody ?? Data()
                if let stream = request.httpBodyStream, data.isEmpty {
                    stream.open(); defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 2048)
                    while true {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        if count <= 0 { break }
                        data.append(contentsOf: buffer.prefix(count))
                    }
                }
                policy.withLock { $0 = String(decoding: data, as: UTF8.self) }
                result = "{}"
            } else { result = policy.withLock { $0 } }
        } else { return (404, #"{"success":false,"errors":[]}"#) }
        return (200, #"{"success":true,"result":\#(result)}"#)
    }
}

private final class RetentionProtocol: URLProtocol, @unchecked Sendable {
    static let fixtures = Mutex<[String: RetentionFixture]>([:])
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "api.cloudflare.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let state = Self.fixtures.withLock { $0[request.value(forHTTPHeaderField: "X-Retention-Fixture") ?? ""] }
        let (code, body) = state?.answer(request) ?? (500, "{}")
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class RetentionFixtureCleanup: NSObject, URLSessionDelegate {
    let id: String
    init(id: String) { self.id = id }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        _ = RetentionProtocol.fixtures.withLock { $0.removeValue(forKey: id) }
    }
}
