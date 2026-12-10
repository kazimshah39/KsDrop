import AppKit
import AuthenticationServices
import CryptoKit
import Security

struct CloudflareOAuthConfiguration {
    let clientID: String
    let redirect: URL
    let scopes: String

    static func load(from bundle: Bundle = .main) throws -> Self {
        guard let clientID = bundle.object(forInfoDictionaryKey: "CloudflareOAuthClientID") as? String,
              let redirectString = bundle.object(forInfoDictionaryKey: "CloudflareOAuthRedirectURI") as? String,
              let redirect = URL(string: redirectString), redirect.scheme == "ksdrop-cloudflare", redirect.host == "callback",
              redirect.user == nil, redirect.password == nil, redirect.port == nil, redirect.fragment == nil, redirect.query == nil,
              let scopes = bundle.object(forInfoDictionaryKey: "CloudflareOAuthScopes") as? String,
              !clientID.isEmpty, !scopes.isEmpty else {
            throw SetupIssue("Cloudflare sign-in isn’t configured in this build.")
        }
        return .init(clientID: clientID, redirect: redirect, scopes: scopes)
    }
}

struct CloudflareOAuthAttempt {
    private let config: CloudflareOAuthConfiguration
    private let verifier: String
    private let state: String

    init(config: CloudflareOAuthConfiguration, verifier: String, state: String) {
        self.config = config
        self.verifier = verifier
        self.state = state
    }

    init(config: CloudflareOAuthConfiguration) throws {
        try self.init(config: config, verifier: Self.random(), state: Self.random())
    }

    var authorizationURL: URL {
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var url = URLComponents(string: "https://dash.cloudflare.com/oauth2/auth")!
        url.queryItems = [
            .init(name: "client_id", value: config.clientID), .init(name: "redirect_uri", value: config.redirect.absoluteString),
            .init(name: "response_type", value: "code"), .init(name: "scope", value: config.scopes),
            .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state)
        ]
        return url.url!
    }

    func code(from callback: URL) throws -> String {
        let values = URLComponents(url: callback, resolvingAgainstBaseURL: false)
        let query = values?.queryItems ?? []
        let states = query.filter { $0.name == "state" }
        guard callback.scheme == config.redirect.scheme, callback.host == config.redirect.host,
              callback.path == config.redirect.path, callback.user == nil, callback.password == nil,
              callback.port == nil, callback.fragment == nil, states.count == 1, states[0].value == state else {
            throw SetupIssue("The Cloudflare sign-in reply didn’t match this request. Connect again.")
        }
        if query.contains(where: { $0.name == "error" && $0.value == "access_denied" }) { throw CancellationError() }
        let codes = query.filter { $0.name == "code" }
        guard !query.contains(where: { $0.name == "error" }), codes.count == 1,
              let code = codes[0].value, !code.isEmpty else {
            throw SetupIssue("Cloudflare didn’t finish sign-in. Connect again.")
        }
        return code
    }

    func exchange(code: String, session: URLSession = CloudflareHTTP.direct) async throws -> String {
        struct Token: Decodable { let access_token: String; let token_type: String }
        var request = URLRequest(url: URL(string: "https://dash.cloudflare.com/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let fields = [("grant_type", "authorization_code"), ("client_id", config.clientID),
                      ("redirect_uri", config.redirect.absoluteString), ("code", code), ("code_verifier", verifier)]
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: safe) ?? "")
        }.joined(separator: "&").utf8)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let token = try? JSONDecoder().decode(Token.self, from: data),
              token.token_type.lowercased() == "bearer", !token.access_token.isEmpty else {
            throw SetupIssue("Cloudflare couldn’t complete sign-in. Try connecting again.")
        }
        return token.access_token
    }

    private static func random() throws -> String {
        var bytes = Data(count: 32)
        let result = bytes.withUnsafeMutableBytes { raw in SecRandomCopyBytes(kSecRandomDefault, raw.count, raw.baseAddress!) }
        guard result == errSecSuccess else { throw SetupIssue("KsDrop couldn’t start a secure Cloudflare sign-in.") }
        return base64URL(bytes)
    }

    private static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

@MainActor
final class CloudflareSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<URL, any Error>?
    private var window: NSWindow?

    func signIn() async throws -> String {
        let config = try CloudflareOAuthConfiguration.load()
        let attempt = try CloudflareOAuthAttempt(config: config)
        let callback: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, session == nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
                    continuation.resume(throwing: SetupIssue("Open Cloudflare R2 in KsDrop and try again."))
                    return
                }
                self.window = window
                pending = continuation
                let session = ASWebAuthenticationSession(url: attempt.authorizationURL, callback: .customScheme(config.redirect.scheme!)) { @Sendable [weak self] url, error in
                    Task { @MainActor in
                        if let url { self?.finish(.success(url)) }
                        else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { self?.finish(.failure(CancellationError())) }
                        else { self?.finish(.failure(SetupIssue("Couldn’t open Cloudflare sign-in. Try again."))) }
                    }
                }
                self.session = session
                session.presentationContextProvider = self
                if !session.start() { finish(.failure(SetupIssue("Couldn’t open Cloudflare sign-in. Try again."))) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
        return try await attempt.exchange(code: attempt.code(from: callback))
    }

    func cancel() {
        session?.cancel()
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<URL, any Error>) {
        let continuation = pending
        pending = nil
        session = nil
        window = nil
        continuation?.resume(with: result)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window ?? ASPresentationAnchor()
    }
}
