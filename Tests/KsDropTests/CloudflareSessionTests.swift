import Foundation
import Synchronization
import XCTest
@testable import KsDrop

@MainActor
final class CloudflareSessionTests: XCTestCase {
    private var config: CloudflareOAuthConfiguration {
        .init(clientID: "fixture-client", redirect: URL(string: "ksdrop-cloudflare://callback")!,
              scopes: "workers-r2.write", allowsOfflineAccess: true)
    }

    func testOneBrowserSignInThenStoredRotationAndForget() async throws {
        let fixture = SessionFixture()
        var session = makeSession(fixture)
        let first = try await session.accessToken { fixture.prompts += 1 }
        let cached = try await session.accessToken { fixture.prompts += 1 }
        XCTAssertEqual(first, "access-first")
        XCTAssertEqual(cached, first)
        XCTAssertEqual(fixture.prompts, 1)
        XCTAssertEqual(fixture.credential?.token, "refresh-first")

        session = makeSession(fixture) // Simulate restarting the app.
        let rotated = try await session.accessToken { fixture.prompts += 1 }
        XCTAssertEqual(rotated, "access-rotated")
        XCTAssertEqual(fixture.renewals, ["refresh-first"])
        XCTAssertEqual(fixture.credential?.token, "refresh-rotated")
        XCTAssertEqual(fixture.prompts, 1)
        try session.forget()
        XCTAssertNil(fixture.credential)
        XCTAssertFalse(session.hasSignIn)
        _ = try await session.accessToken { fixture.prompts += 1 }
        XCTAssertEqual(fixture.prompts, 2)
    }

    func testOnlyDefinitiveRefreshRejectionOpensBrowser() async throws {
        let fixture = SessionFixture()
        fixture.credential = .init(clientID: config.clientID, scopes: config.scopes, token: "known")
        fixture.refreshAction = { throw URLError(.notConnectedToInternet) }
        let session = makeSession(fixture)
        do { _ = try await session.accessToken { fixture.prompts += 1 }; XCTFail("Expected network error") }
        catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
        XCTAssertEqual(fixture.credential?.token, "known")
        XCTAssertEqual(fixture.prompts, 0)

        fixture.refreshAction = { throw CloudflareOAuthEndpoint.Failure.invalidGrant }
        _ = try await session.accessToken { fixture.prompts += 1 }
        XCTAssertEqual(fixture.prompts, 1)
        XCTAssertEqual(fixture.credential?.token, "refresh-first")
    }

    func testSessionOnlyClientDoesNotRequestOfflineAccessAndReusesInMemory() async throws {
        let fixture = SessionFixture()
        let config = CloudflareOAuthConfiguration(clientID: config.clientID, redirect: config.redirect, scopes: config.scopes)
        let session = makeSession(fixture, config: config)
        _ = try await session.accessToken { fixture.prompts += 1 }
        _ = try await session.accessToken { fixture.prompts += 1 }
        XCTAssertNil(fixture.credential)
        XCTAssertEqual(fixture.authorizedScopes, ["workers-r2.write"])
        XCTAssertEqual(fixture.prompts, 1)
        fixture.clock = fixture.clock.addingTimeInterval(3_600)
        _ = try await session.accessToken { fixture.prompts += 1 }
        XCTAssertEqual(fixture.prompts, 2)
    }

    func testParallelCallsShareRefreshAndPersistRotationAfterCallerCancels() async throws {
        let fixture = SessionFixture()
        fixture.credential = .init(clientID: config.clientID, scopes: config.scopes, token: "old")
        let gate = RefreshGate()
        fixture.refreshAction = { await gate.wait() }
        let session = makeSession(fixture)
        let a = Task { try await session.accessToken { fixture.prompts += 1 } }
        await gate.awaitStarted()
        let b = Task { try await session.accessToken { fixture.prompts += 1 } }
        a.cancel()
        await gate.finish()
        do { _ = try await a.value; XCTFail("Caller was cancelled") }
        catch { XCTAssertTrue(error is CancellationError) }
        let token = try await b.value
        XCTAssertEqual(token, "access-rotated")
        XCTAssertEqual(fixture.renewals, ["old"])
        XCTAssertEqual(fixture.credential?.token, "refresh-rotated")
        XCTAssertEqual(fixture.prompts, 0)
    }

    func testWriteCannotOpenBrowserAndRejectedAccessCanBeRenewed() async throws {
        let fixture = SessionFixture()
        let session = makeSession(fixture)
        do { _ = try await session.accessToken(interactive: false) { fixture.prompts += 1 }; XCTFail("Expected explicit sign-in first") }
        catch { XCTAssertEqual(fixture.prompts, 0) }
        let first = try await session.accessToken { fixture.prompts += 1 }
        let write = try await session.accessToken(interactive: false) { fixture.prompts += 1 }
        XCTAssertEqual(write, first)
        session.rejectAccessToken(first)
        let renewed = try await session.accessToken { fixture.prompts += 1 }
        XCTAssertEqual(renewed, "access-rotated")
        XCTAssertEqual(fixture.prompts, 1)
    }

    func testRefreshEndpointPostsOnlyPublicClientFields() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefreshProtocol.self]
        let urlSession = URLSession(configuration: configuration)
        defer { urlSession.invalidateAndCancel() }
        let reply = try await CloudflareOAuthEndpoint(session: urlSession).refresh("old+/=", clientID: "fixture-client")
        XCTAssertEqual(reply.accessToken, "access-rotated")
        XCTAssertEqual(reply.refreshToken, "refresh-rotated")
    }

    private func makeSession(_ fixture: SessionFixture, config: CloudflareOAuthConfiguration? = nil) -> CloudflareSession {
        let config = config ?? self.config
        return .init(configuration: { config }, load: { fixture.credential }, save: { fixture.credential = $0 }, authorize: {
            fixture.authorizedScopes.append($0.requestedScopes)
            return .init(accessToken: "access-first", tokenType: "Bearer", expiresIn: 3_600, refreshToken: "refresh-first")
        }, renew: { token, _ in
            fixture.renewals.append(token)
            if let action = fixture.refreshAction { return try await action() }
            return .init(accessToken: "access-rotated", tokenType: "Bearer", expiresIn: 3_600, refreshToken: "refresh-rotated")
        }, now: { fixture.clock })
    }
}

@MainActor
private final class SessionFixture {
    var credential: CloudflareRefreshCredential?
    var prompts = 0
    var renewals: [String] = []
    var authorizedScopes: [String] = []
    var clock = Date(timeIntervalSince1970: 1_796_792_000)
    var refreshAction: (() async throws -> CloudflareOAuthTokens)?
}

private actor RefreshGate {
    private var start: CheckedContinuation<Void, Never>?
    private var reply: CheckedContinuation<CloudflareOAuthTokens, Never>?
    func awaitStarted() async {
        if reply != nil { return }
        await withCheckedContinuation { start = $0 }
    }
    func wait() async -> CloudflareOAuthTokens {
        await withCheckedContinuation {
            reply = $0
            start?.resume()
            start = nil
        }
    }
    func finish() {
        reply?.resume(returning: .init(accessToken: "access-rotated", tokenType: "Bearer", expiresIn: 3_600, refreshToken: "refresh-rotated"))
        reply = nil
    }
}

private final class RefreshProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream, body.isEmpty {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                body.append(contentsOf: bytes.prefix(count))
            }
        }
        let expected = "grant_type=refresh_token&client_id=fixture-client&refresh_token=old%2B%2F%3D"
        let valid = request.url?.absoluteString == "https://dash.cloudflare.com/oauth2/token" && request.httpMethod == "POST"
            && request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded"
            && String(decoding: body, as: UTF8.self) == expected
        let response = HTTPURLResponse(url: request.url!, statusCode: valid ? 200 : 400, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"access_token":"access-rotated","token_type":"Bearer","expires_in":3600,"refresh_token":"refresh-rotated"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
