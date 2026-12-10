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

    @MainActor func testProvisionAddsOnlyScopedRulesAndSavesAfterBothChecks() async throws {
        let origin = FileRequestController.pageOrigin
        let box = FixtureBox(verified: true)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fictional-management", session: session, verifyPublicUpload: { saved in
            XCTAssertEqual(saved.connection.bucket, "fixture-bucket")
            XCTAssertNotEqual(saved.secret, "fixture-token")
        }, verifyRequests: { _, observed, hosts in
            XCTAssertEqual(observed, origin)
            XCTAssertEqual(Set(hosts), ["files.example.com", "also.example.com"])
            return .init(privacy: .passed, browserUploads: .passed)
        }, propagationDelays: [])
        let selection = try await selected(using: setup)
        var saved: SavedR2Connection?
        try await setup.provision(selection, allowDisableDevelopmentURL: false, existing: nil, origin: origin) { saved = $0 }
        XCTAssertTrue(saved?.provisionedByKsDrop == true)
        let entries = box.requests.withLock { $0 }
        let request = try XCTUnwrap(entries.first { $0.method == "POST" && $0.path.hasSuffix("/tokens") })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let policies = try XCTUnwrap(json["policies"] as? [[String: Any]])
        XCTAssertEqual(policies.first?["resources"] as? [String: String], ["com.cloudflare.edge.r2.bucket.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_default_fixture-bucket": "*"])
        let cors = try XCTUnwrap(entries.first { $0.method == "PUT" && $0.path.hasSuffix("/cors") })
        let rules = try XCTUnwrap((JSONSerialization.jsonObject(with: cors.body) as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules.last?["id"] as? String, "existing-rule")
        XCTAssertEqual(rules.last?["maxAgeSeconds"] as? Int, 123)
        let waf = try XCTUnwrap(entries.first { $0.method == "POST" && $0.path.hasSuffix("/rules") })
        let expression = try XCTUnwrap((JSONSerialization.jsonObject(with: waf.body) as? [String: Any])?["expression"] as? String)
        XCTAssertTrue(expression.contains("files.example.com") && expression.contains("also.example.com") && expression.contains("/_ksdrop-incoming/"))
        XCTAssertFalse(entries.contains { $0.method == "DELETE" })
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

    @MainActor func testRetriesNewCredentialAndProtectionBeforeSaving() async throws {
        let box = FixtureBox(verified: true)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let attempts = Mutex((uploads: 0, privacy: 0))
        let setup = CloudflareSetup(accessToken: "fictional-management", session: session, verifyPublicUpload: { _ in
            let count = attempts.withLock { $0.uploads += 1; return $0.uploads }
            if count == 1 { throw R2Issue.http(403) }
        }, verifyRequests: { _, _, _ in
            let count = attempts.withLock { $0.privacy += 1; return $0.privacy }
            return .init(privacy: count == 1 ? .needsAttention("Rule not applied yet") : .passed, browserUploads: .passed)
        }, propagationDelays: [.zero])
        let selection = try await selected(using: setup)
        var saved = false
        try await setup.provision(selection, allowDisableDevelopmentURL: false, existing: nil, origin: FileRequestController.pageOrigin) { _ in saved = true }
        XCTAssertTrue(saved)
        let counts = attempts.withLock { $0 }
        XCTAssertEqual(counts.uploads, 2)
        XCTAssertEqual(counts.privacy, 2)
    }

    @MainActor func testPublicDevelopmentURLRequiresApprovalBeforeAnyWrite() async throws {
        let box = FixtureBox(verified: false)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fictional-management", session: session)
        let selection = try await selected(using: setup)
        do {
            try await setup.provision(selection, allowDisableDevelopmentURL: false, existing: nil, origin: FileRequestController.pageOrigin) { _ in
                XCTFail("Must not save without approval")
            }
            XCTFail("Approval is required")
        } catch { XCTAssertTrue(error.localizedDescription.contains("r2.dev")) }
        XCTAssertTrue(box.requests.withLock { $0.allSatisfy { $0.method == "GET" } })
    }

    @MainActor func testProvisionDoesNotSaveWhenPrivacyFailsAndRevokesNewKey() async throws {
        let box = FixtureBox(verified: true)
        let session = FixtureProtocol.session(box)
        defer { session.invalidateAndCancel(); FixtureProtocol.remove(box) }
        let setup = CloudflareSetup(accessToken: "fictional-management", session: session, verifyPublicUpload: { _ in }, verifyRequests: { _, _, _ in
            .init(privacy: .needsAttention("Not private"), browserUploads: .passed)
        }, propagationDelays: [])
        let selection = try await selected(using: setup)
        do {
            try await setup.provision(selection, allowDisableDevelopmentURL: false, existing: nil, origin: FileRequestController.pageOrigin) { _ in
                XCTFail("No connection should be saved if incoming files are public")
            }
            XCTFail("Expected a privacy failure")
        } catch { XCTAssertEqual(error.localizedDescription, "Not private") }
        XCTAssertTrue(box.requests.withLock { $0.contains { $0.method == "DELETE" && $0.path.hasSuffix("/tokens/cccccccccccccccccccccccccccccccc") } })
    }

    @MainActor private func selected(using setup: CloudflareSetup) async throws -> CloudflareSetup.Selection {
        let accounts = try await setup.accounts()
        let account = try XCTUnwrap(accounts.first)
        let buckets = try await setup.buckets(account)
        let bucket = try XCTUnwrap(buckets.first)
        let domains = try await setup.domains(account: account, bucket: bucket)
        return .init(account: account, bucket: bucket, domain: try XCTUnwrap(domains.first))
    }
}

private final class FixtureBox: Sendable {
    struct Entry { let method: String; let path: String; let body: Data }
    let id = UUID().uuidString
    let requests = Mutex<[Entry]>([])
    private let verified: Bool
    init(verified: Bool) { self.verified = verified }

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
            result = #"{"domains":[{"domain":"files.example.com","zoneId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","enabled":true,"status":{"ownership":"active","ssl":"active"}},{"domain":"also.example.com","zoneId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","enabled":true,"status":{"ownership":"active","ssl":"active"}}]}"#
        case ("GET", let path) where path.hasSuffix("/domains/managed"):
            result = "{\"enabled\":\(!verified)}"
        case ("GET", let path) where path.hasSuffix("/permission_groups"):
            result = #"[{"id":"dddddddddddddddddddddddddddddddd","name":"Workers R2 Storage Bucket Item Write"}]"#
        case ("POST", let path) where path.hasSuffix("/tokens"):
            result = #"{"id":"cccccccccccccccccccccccccccccccc","value":"fixture-token"}"#
        case (_, let path) where path.hasSuffix("/entrypoint") || path.hasSuffix("/rules"):
            result = #"{"id":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","rules":[]}"#
        case ("GET", let path) where path.hasSuffix("/cors"):
            result = #"{"rules":[{"id":"existing-rule","allowed":{"origins":["https://existing.example.com"],"methods":["GET"]},"maxAgeSeconds":123}]}"#
        case ("PUT", let path) where path.hasSuffix("/cors"): return (204, "")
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
