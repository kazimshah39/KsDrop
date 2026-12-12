import Foundation
import Synchronization
import XCTest
@testable import KsDrop

final class CloudflareSetupTests: XCTestCase {
    func testPKCEAndCallbackValidation() throws {
        let cfg = CloudflareOAuthConfiguration(clientID: "fictional", redirect: URL(string: "ksdrop-cloudflare://callback")!, scopes: "scope-a scope-b")
        let attempt = CloudflareOAuthAttempt(config: cfg, verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "state-value")
        let query = try XCTUnwrap(URLComponents(url: attempt.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first { $0.name == "code_challenge" }?.value, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        XCTAssertEqual(query.first { $0.name == "state" }?.value, "state-value")
        XCTAssertNil(query.first { $0.name == "client_secret" })
        XCTAssertEqual(try attempt.code(from: URL(string: "ksdrop-cloudflare://callback?state=state-value&code=abc")!), "abc")
        XCTAssertThrowsError(try attempt.code(from: URL(string: "ksdrop-cloudflare://callback?state=state-value&error=access_denied")!)) {
            XCTAssertTrue($0 is CancellationError)
        }
        for bad in ["https://callback?state=state-value&code=abc", "ksdrop-cloudflare://different?state=state-value&code=abc",
                    "ksdrop-cloudflare://callback?state=other&code=abc", "ksdrop-cloudflare://callback?state=state-value&state=bad&code=abc"] {
            XCTAssertThrowsError(try attempt.code(from: URL(string: bad)!))
        }
    }

    @MainActor func testPrivateIntakeProvisionsOnlyNewBucketAndReusesIt() async throws {
        let box = FixtureBox(verified: true, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let attempts = Mutex(0)
        let pageOrigin = "https://files.example.com"
        let setup = CloudflareSetup(accessToken: "fixture", session: session, verifyPublicUpload: { _ in
            XCTFail("Private setup must not probe public uploads")
        }, verifyRequests: { saved, origin, _ in
            XCTAssertNil(saved.connection.domain)
            XCTAssertEqual(origin, pageOrigin)
            if attempts.withLock({ $0 += 1; return $0 }) == 1 { throw R2Issue.http(403) }
            return .init(privacy: .passed, browserUploads: .passed)
        }, propagationDelays: [.zero])
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        var saved: SavedR2Connection?
        try await setup.provisionPrivateIntake(account: account, existing: nil, origin: "https://files.example.com") { saved = $0 }
        let created = try XCTUnwrap(saved)
        let bucket = created.connection.bucket
        XCTAssertEqual(bucket, CloudflareSetup.intakeName(account.id))
        XCTAssertEqual(created.intakeBucketID, FixtureBox.bucketID)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        try await setup.provisionPrivateIntake(account: account, existing: created, origin: "https://files.example.com") {
            XCTAssertEqual($0.connection, created.connection)
        }
        // Simulate a fresh Mac with no Keychain record.
        try await setup.provisionPrivateIntake(account: account, existing: nil, origin: pageOrigin) {
            XCTAssertEqual($0.connection.bucket, bucket)
            XCTAssertEqual($0.intakeBucketID, created.intakeBucketID)
        }
        let requests = box.requests.withLock { $0 }
        XCTAssertEqual(requests.filter { $0.method == "POST" && $0.path.hasSuffix("/buckets") }.count, 1)
        XCTAssertEqual(requests.filter { $0.method == "POST" && $0.path.hasSuffix("/tokens") }.count, 2)
        XCTAssertEqual(requests.filter { $0.method == "PUT" && $0.path.hasSuffix("/cors") }.count, 1)
        let token = try XCTUnwrap(requests.first { $0.method == "POST" && $0.path.hasSuffix("/tokens") })
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: token.body) as? [String: Any])
        let policies = try XCTUnwrap(payload["policies"] as? [[String: Any]])
        XCTAssertEqual(policies.first?["resources"] as? [String: String], ["com.cloudflare.edge.r2.bucket.\(account.id)_default_\(bucket)": "*"])
        XCTAssertTrue(requests.contains { $0.method == "PUT" && $0.path.hasSuffix("/\(bucket)/cors") })
        XCTAssertFalse(requests.contains { $0.path.contains("/zones/") || $0.path.contains("/fixture-bucket/") || $0.method == "DELETE" })
    }

    @MainActor func testManagedPublicBucketCreatesOnceAndRecoversWithoutChangingRules() async throws {
        let box = FixtureBox(verified: true, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fixture", session: session, verifyPublicUpload: { saved in
            XCTAssertEqual(saved.connection.domain, "https://\(FixtureBox.managedHost)")
        }, propagationDelays: [])
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        let name = CloudflareSetup.publicName(account.id)
        var saved: SavedR2Connection?
        try await setup.provisionManagedSharing(account: account, existing: nil) { saved = $0 }
        XCTAssertEqual(saved?.connection.bucket, name)
        try await setup.provisionManagedSharing(account: account, existing: saved) {
            XCTAssertEqual($0.connection, saved?.connection)
        }
        // A second Mac has no local key; only the bucket-bound record allows reuse.
        try await setup.provisionManagedSharing(account: account, existing: nil) {
            XCTAssertEqual($0.connection.bucket, name)
        }
        let writes = box.requests.withLock { $0.filter { $0.method != "GET" } }
        XCTAssertEqual(writes.filter { $0.path.hasSuffix("/buckets") }.count, 1)
        XCTAssertEqual(writes.filter { $0.path.hasSuffix("/\(name)/cors") }.count, 1)
        XCTAssertEqual(writes.filter { $0.path.hasSuffix("/\(name)/domains/managed") }.count, 1)
        XCTAssertEqual(writes.filter { $0.path.hasSuffix("/tokens") }.count, 2)
        XCTAssertEqual(writes.count, 5)

        box.managedEnabled.withLock { $0 = false }
        box.requests.withLock { $0 = [] }
        do { _ = try await setup.prepareManagedSharing(account: account, bucket: .init(name: name)); XCTFail("Must not re-enable an existing bucket") }
        catch { XCTAssertTrue(error.localizedDescription.contains("is off")) }
        XCTAssertTrue(box.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
        box.managedEnabled.withLock { $0 = true }
        box.bucketID.withLock { $0 = String(repeating: "e", count: 32) }
        do { _ = try await setup.prepareManagedSharing(account: account, bucket: .init(name: name)); XCTFail("Copied marker must not authorize a replacement bucket") }
        catch { XCTAssertTrue(error.localizedDescription.contains("wasn’t verified")) }
        XCTAssertTrue(box.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
    }

    func testManagedPublicNameCollisionDoesNotWriteAnything() async throws {
        let box = FixtureBox(verified: false, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fixture", session: session)
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        let name = CloudflareSetup.publicName(account.id)
        box.intake.withLock { $0 = name }
        do { _ = try await setup.prepareManagedSharing(account: account, bucket: .init(name: name)); XCTFail("Do not adopt a matching name") }
        catch { XCTAssertTrue(error.localizedDescription.contains("wasn’t verified")) }
        XCTAssertTrue(box.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
    }

    func testLiveManagedPublicBucket() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["KSDROP_PUBLIC_BUCKET_LIVE"] == "1" else { throw XCTSkip("No disposable public bucket configured.") }
        let accountID = try XCTUnwrap(env["KSDROP_PUBLIC_BUCKET_ACCOUNT"])
        let name = try XCTUnwrap(env["KSDROP_PUBLIC_BUCKET_FIXTURE"])
        let token = try XCTUnwrap(env["KSDROP_PUBLIC_BUCKET_TOKEN"])
        guard name.hasPrefix("ksdrop-public-qa-") else { throw SetupIssue("Use a disposable fixture bucket.") }
        let account = CloudflareSetup.Account(id: accountID, name: "QA")
        let setup = CloudflareSetup(accessToken: token)
        let bucket = CloudflareSetup.Bucket(name: name)
        let created = try await setup.prepareManagedSharing(account: account, bucket: bucket)
        XCTAssertTrue(R2Connection.isManagedHost(created.host))
        let recovered = try await setup.prepareManagedSharing(account: account, bucket: bucket)
        XCTAssertEqual(recovered.id, created.id)
        XCTAssertEqual(recovered.host, created.host)
        // The shell harness removes the fixture; no production bucket is used.
    }

    @MainActor func testProvisionSharingWithOnlyManagedAddressDoesNotChangePolicies() async throws {
        let box = FixtureBox(verified: false, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let probed = Mutex(false)
        let setup = CloudflareSetup(accessToken: "fictional-management", session: session, verifyPublicUpload: { saved in
            XCTAssertEqual(saved.connection.domain, "https://\(FixtureBox.managedHost)")
            probed.withLock { $0 = true }
        }, verifyRequests: { _, _, _ in
            XCTFail("Sharing must not configure or probe File Requests")
            throw SetupIssue("Unexpected privacy check")
        }, propagationDelays: [])
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        let bucket = CloudflareSetup.Bucket(name: "fixture-bucket")
        let domains = try await setup.domains(account: account, bucket: bucket)
        XCTAssertTrue(domains.isEmpty)
        let managed = try await setup.managedDomain(account: account, bucket: bucket)
        let host = try XCTUnwrap(managed.publicHost)
        var saved: SavedR2Connection?
        try await setup.provisionSharing(account: account, bucket: bucket, host: host, existing: nil) { connection in
            XCTAssertTrue(probed.withLock { $0 })
            saved = connection
        }
        XCTAssertEqual(saved?.connection.domain, "https://\(host)")
        XCTAssertEqual(box.requests.withLock { $0.filter { $0.method != "GET" }.map(\.path) }, ["/client/v4/accounts/\(account.id)/tokens"])
    }

    @MainActor func testDisabledManagedAddressCannotBeSelectedForSharing() async throws {
        let box = FixtureBox(verified: true, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fictional-management", session: session)
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        do {
            try await setup.provisionSharing(account: account, bucket: .init(name: "fixture-bucket"), host: FixtureBox.managedHost, existing: nil) { _ in
                XCTFail("Must not save a disabled address")
            }
            XCTFail("Expected the disabled address to fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("no longer available")) }
        XCTAssertTrue(box.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
    }

    func testPendingCertificateStillRequiresActiveDomainOwnership() throws {
        let data = Data(#"[{"domain":"pending.example.com","enabled":true,"status":{"ownership":"active","ssl":"pending"}},{"domain":"inactive.example.com","enabled":true,"status":{"ownership":"pending","ssl":"active"}}]"#.utf8)
        let domains = try JSONDecoder().decode([CloudflareSetup.Domain].self, from: data)
        XCTAssertEqual(domains.filter(\.canVerify).map(\.domain), ["pending.example.com"])
    }

    func testCORSDoesNotDuplicateAnExistingExactRule() throws {
        let rule: [String: Any] = ["id": "KsDrop File Requests", "allowed": ["origins": ["https://guest.example.com"], "methods": ["PUT"], "headers": ["content-type", "if-none-match"]]]
        let unrelated: [String: Any] = ["id": "other", "allowed": ["origins": ["https://other.example.com"], "methods": ["GET"]]]
        let encoded = try JSONSerialization.data(withJSONObject: ["result": ["rules": [unrelated, rule]]])
        XCTAssertNil(try CloudflareSetup.mergeCORS(encoded, rule: rule))

        let old: [String: Any] = ["id": "KsDrop File Requests", "allowed": ["origins": ["https://old.example.com"], "methods": ["PUT"]]]
        let changed = try JSONSerialization.data(withJSONObject: ["result": ["rules": [unrelated, old]]])
        let merged = try XCTUnwrap(CloudflareSetup.mergeCORS(changed, rule: rule))
        XCTAssertEqual(merged.compactMap { $0["id"] as? String }, ["KsDrop File Requests", "other"])
    }

    @MainActor func testFailedPrivacyVerificationRevokesNewKeyButKeepsRecoverableBucket() async throws {
        let box = FixtureBox(verified: true, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fixture", session: session, verifyRequests: { _, _, _ in
            .init(privacy: .needsAttention("Not private"), browserUploads: .passed)
        }, propagationDelays: [])
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        do {
            try await setup.provisionPrivateIntake(account: account, existing: nil, origin: "https://files.example.com") { _ in
                XCTFail("Public intake must not be saved")
            }
            XCTFail("Expected a privacy failure")
        } catch { XCTAssertEqual(error.localizedDescription, "Not private") }
        let deletions = box.requests.withLock { $0.filter { $0.method == "DELETE" }.map(\.path) }
        XCTAssertEqual(deletions.count, 1)
        XCTAssertTrue(deletions.first?.hasSuffix("/tokens/cccccccccccccccccccccccccccccccc") == true)
        let retry = CloudflareSetup(accessToken: "fixture", session: session, verifyRequests: { _, _, _ in
            .init(privacy: .passed, browserUploads: .passed)
        }, propagationDelays: [])
        try await retry.provisionPrivateIntake(account: account, existing: nil, origin: "https://files.example.com") {
            XCTAssertEqual($0.connection.bucket, CloudflareSetup.intakeName(account.id))
        }
        XCTAssertEqual(box.requests.withLock { $0.filter { $0.method == "POST" && $0.path.hasSuffix("/buckets") }.count }, 1)
    }

    @MainActor func testRevokedLocalKeyIsReplacedWithoutRevokingOtherKeys() async throws {
        let box = FixtureBox(verified: true, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fixture", session: session, verifyRequests: { saved, _, _ in
            if saved.connection.accessKeyID == "revoked" { throw R2Issue.http(403) }
            return .init(privacy: .passed, browserUploads: .passed)
        }, propagationDelays: [])
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        let origin = "https://files.example.com"
        var saved: SavedR2Connection?
        try await setup.provisionPrivateIntake(account: account, existing: nil, origin: origin) { saved = $0 }
        let created = try XCTUnwrap(saved)
        let connection = try R2Connection(accountID: account.id, bucket: created.connection.bucket, domain: nil, accessKeyID: "revoked")
        let old = SavedR2Connection(connection: connection, secret: "fixture", provisionedByKsDrop: true, intakeBucketID: created.intakeBucketID)
        try await setup.provisionPrivateIntake(account: account, existing: old, origin: origin) {
            XCTAssertEqual($0.connection, created.connection)
        }
        let requests = box.requests.withLock { $0 }
        XCTAssertEqual(requests.filter { $0.method == "POST" && $0.path.hasSuffix("/tokens") }.count, 2)
        XCTAssertFalse(requests.contains { $0.method == "DELETE" })
    }

    @MainActor func testReplacedSavedBucketIsNotAdoptedOrModified() async throws {
        let box = FixtureBox(verified: true, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fixture", session: session)
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        let connection = try R2Connection(accountID: account.id, bucket: CloudflareSetup.intakeName(account.id), domain: nil, accessKeyID: "old-key")
        let old = SavedR2Connection(connection: connection, secret: "fixture", provisionedByKsDrop: true, intakeBucketID: String(repeating: "e", count: 32))
        do {
            try await setup.provisionPrivateIntake(account: account, existing: old, origin: "https://files.example.com") { _ in
                XCTFail("An old Keychain record must not authorize a replaced bucket")
            }
            XCTFail("Expected bucket ID mismatch")
        } catch { XCTAssertTrue(error.localizedDescription.contains("replaced")) }
        XCTAssertTrue(box.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
    }

    @MainActor func testUnmarkedNameCollisionMakesNoChanges() async throws {
        let box = FixtureBox(verified: true, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fixture", session: session)
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        box.intake.withLock { $0 = CloudflareSetup.intakeName(account.id) }
        do {
            try await setup.provisionPrivateIntake(account: account, existing: nil, origin: "https://files.example.com") { _ in
                XCTFail("Do not adopt a bucket because its name matches")
            }
            XCTFail("Expected ownership verification to fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("couldn’t verify")) }
        XCTAssertTrue(box.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
    }

    @MainActor func testRecheckOfPublicIntakeNeverDisablesAccessOrDeletesBucket() async throws {
        let box = FixtureBox(verified: false, hasCustomDomain: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fixture", session: session)
        let account = CloudflareSetup.Account(id: String(repeating: "a", count: 32), name: "Fixture")
        let connection = try R2Connection(accountID: account.id, bucket: "ksdrop-incoming-fixture", domain: nil, accessKeyID: "key")
        do {
            try await setup.provisionPrivateIntake(account: account, existing: .init(connection: connection, secret: "fixture"), origin: "https://files.example.com") { _ in
                XCTFail("Public intake must not be saved")
            }
            XCTFail("Expected the public route to fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("public access")) }
        XCTAssertTrue(box.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
    }


}

private final class FixtureBox: Sendable {
    struct Entry { let method: String; let path: String; let body: Data }
    let id = UUID().uuidString
    let requests = Mutex<[Entry]>([])
    static let managedHost = "pub-0123456789abcdef0123456789abcdef.r2.dev"
    static let bucketID = "0123456789abcdef0123456789abcdef"
    let intake = Mutex<String?>(nil)
    let bucketID = Mutex(FixtureBox.bucketID)
    private let cors = Mutex(#"{"rules":[{"id":"existing-rule","allowed":{"origins":["https://existing.example.com"],"methods":["GET"]},"maxAgeSeconds":123}]}"#)
    let managedEnabled: Mutex<Bool>
    private let hasCustomDomain: Bool
    init(verified: Bool, hasCustomDomain: Bool = true) {
        managedEnabled = Mutex(!verified)
        self.hasCustomDomain = hasCustomDomain
    }

    func respond(_ request: URLRequest) -> (Int, String) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        requests.withLock { $0.append(.init(method: method, path: path, body: body)) }
        let result: String
        switch (method, path) {
        case ("GET", let path) where path.hasSuffix("/accounts"):
            result = #"[{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"Fixture"}]"#
        case ("GET", let path) where path.hasSuffix("/buckets"):
            result = #"{"buckets":[{"name":"fixture-bucket"}]}"#
        case ("GET", let path) where path.hasSuffix("/domains/custom"):
            if !hasCustomDomain { result = #"{"domains":[]}"#; break }
            result = #"{"domains":[{"domain":"files.example.com","zoneId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","enabled":true,"status":{"ownership":"active","ssl":"active"}},{"domain":"also.example.com","zoneId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","enabled":true,"status":{"ownership":"active","ssl":"active"}}]}"#
        case ("GET", let path) where path.hasSuffix("/domains/managed"), ("PUT", let path) where path.hasSuffix("/domains/managed"):
            if method == "PUT" { managedEnabled.withLock { $0 = true } }
            result = "{\"enabled\":\(managedEnabled.withLock { $0 }),\"domain\":\"\(Self.managedHost)\",\"bucketId\":\"\(bucketID.withLock { $0 })\"}"
        case ("GET", let path) where (path.contains("/buckets/ksdrop-incoming-") || path.contains("/buckets/ksdrop-public-")) && !path.hasSuffix("/cors"):
            guard let name = intake.withLock({ $0 }), path.hasSuffix("/\(name)") else {
                return (404, #"{"success":false,"errors":[{"code":10006}]}"#)
            }
            result = "{\"name\":\"\(name)\"}"
        case ("POST", let path) where path.hasSuffix("/buckets"):
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: String], let name = json["name"] else { return (400, "{}") }
            intake.withLock { $0 = name }
            result = "{\"name\":\"\(name)\"}"
        case ("DELETE", let path) where path.contains("/buckets/ksdrop-incoming-"): return (204, "")
        case ("GET", let path) where path.hasSuffix("/permission_groups"):
            result = #"[{"id":"dddddddddddddddddddddddddddddddd","name":"Workers R2 Storage Bucket Item Write"}]"#
        case ("POST", let path) where path.hasSuffix("/tokens"):
            result = #"{"id":"cccccccccccccccccccccccccccccccc","value":"fixture-token"}"#
        case ("GET", let path) where path.hasSuffix("/cors"):
            result = cors.withLock { $0 }
        case ("PUT", let path) where path.hasSuffix("/cors"):
            cors.withLock { $0 = String(decoding: body, as: UTF8.self) }
            return (204, "")
        case ("DELETE", let path) where path.contains("/tokens/"): result = "{}"
        default: return (500, #"{"success":false}"#)
        }
        return (200, "{\"success\":true,\"result\":\(result)}")
    }
}

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let boxes = Mutex<[String: FixtureBox]>([:])
    static func session(_ box: FixtureBox) -> URLSession {
        boxes.withLock { $0[box.id] = box }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [self]
        config.httpAdditionalHeaders = ["X-KsDrop-Fixture": box.id]
        return URLSession(configuration: config)
    }
    static func remove(_ box: FixtureBox) { boxes.withLock { $0[box.id] = nil } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-KsDrop-Fixture"), let box = Self.boxes.withLock({ $0[id] }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        let (code, body) = box.respond(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}
