import CryptoKit
import Foundation
import Security

public struct OAuthTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
}

public protocol TokenStore: Sendable {
    func load() -> OAuthTokens?
    func save(_ tokens: OAuthTokens?)
}

public enum AuthError: Error, Equatable, LocalizedError {
    case notSignedIn
    case cancelled
    case invalidCallback(String)
    /// Google rejected the refresh token (revoked, or expired because the consent screen is in "Testing").
    case sessionExpired
    case tokenEndpoint(Int, String)

    public var errorDescription: String? {
        switch self {
        case .notSignedIn: "Not signed in"
        case .cancelled: "Sign-in was cancelled"
        case .invalidCallback(let detail): "Sign-in failed: \(detail)"
        case .sessionExpired: "Your Google session expired. Sign in again."
        case .tokenEndpoint(let status, let detail): "Google token error \(status): \(detail)"
        }
    }
}

/// One sign-in attempt: open `url` in a web authentication session, then hand the callback to `GoogleAuth.completeSignIn`.
public struct AuthorizationRequest: Sendable {
    public let url: URL
    public let callbackScheme: String
    let state: String
    let codeVerifier: String
}

/// Google OAuth 2.0 for an installed app: authorization code + PKCE, no client secret, tokens kept on the device.
public actor GoogleAuth {
    public static let scope = "https://www.googleapis.com/auth/youtube.force-ssl"
    private static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!

    private let clientID: String
    private let store: TokenStore
    private let transport: HTTPTransport
    private let now: @Sendable () -> Date
    private var refreshTask: Task<OAuthTokens, Error>?

    public init(clientID: String, store: TokenStore, transport: HTTPTransport = URLSessionTransport(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.clientID = clientID
        self.store = store
        self.transport = transport
        self.now = now
    }

    public nonisolated var isSignedIn: Bool { store.load() != nil }

    /// `123-abc.apps.googleusercontent.com` → `com.googleusercontent.apps.123-abc`, the URL scheme Google
    /// assigns to an iOS OAuth client.
    nonisolated var callbackScheme: String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    private nonisolated var redirectURI: String { "\(callbackScheme):/oauth2redirect" }

    public nonisolated func makeAuthorizationRequest() -> AuthorizationRequest {
        let verifier = Self.randomURLSafe(bytes: 48)
        let state = Self.randomURLSafe(bytes: 16)
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.scope),
            URLQueryItem(name: "code_challenge", value: Self.challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        return AuthorizationRequest(url: components.url!, callbackScheme: callbackScheme, state: state, codeVerifier: verifier)
    }

    public func completeSignIn(_ request: AuthorizationRequest, callbackURL: URL) async throws {
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw error == "access_denied" ? AuthError.cancelled : AuthError.invalidCallback(error)
        }
        guard value("state") == request.state else { throw AuthError.invalidCallback("state mismatch") }
        guard let code = value("code") else { throw AuthError.invalidCallback("no authorization code") }
        let response = try await requestTokens([
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": request.codeVerifier,
            "client_id": clientID,
            "redirect_uri": redirectURI,
        ])
        guard let refreshToken = response.refreshToken else { throw AuthError.invalidCallback("no refresh token") }
        store.save(response.tokens(refreshToken: refreshToken, now: now()))
    }

    public func signOut() async {
        refreshTask?.cancel()
        refreshTask = nil
        if let tokens = store.load() {
            var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            request.setForm(["token": tokens.refreshToken])
            _ = try? await transport.send(request) // Best effort; the local tokens go either way.
        }
        store.save(nil)
    }

    /// An access token good for at least another minute, refreshed if needed. Concurrent callers share one refresh.
    public func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let tokens = store.load() else { throw AuthError.notSignedIn }
        if !forceRefresh, tokens.expiresAt.timeIntervalSince(now()) > 60 {
            return tokens.accessToken
        }
        if let refreshTask {
            return try await refreshTask.value.accessToken
        }
        let task = Task { try await refresh(tokens) }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value.accessToken
    }

    private func refresh(_ tokens: OAuthTokens) async throws -> OAuthTokens {
        do {
            let response = try await requestTokens([
                "grant_type": "refresh_token",
                "refresh_token": tokens.refreshToken,
                "client_id": clientID,
            ])
            let refreshed = response.tokens(refreshToken: response.refreshToken ?? tokens.refreshToken, now: now())
            store.save(refreshed)
            return refreshed
        } catch AuthError.tokenEndpoint(let status, let detail) where status == 400 || status == 401 {
            // invalid_grant: the refresh token is dead, so the user has to sign in again.
            if detail.contains("invalid_grant") {
                store.save(nil)
                throw AuthError.sessionExpired
            }
            throw AuthError.tokenEndpoint(status, detail)
        }
    }

    private func requestTokens(_ form: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: Self.tokenURL)
        request.setForm(form)
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else {
            throw AuthError.tokenEndpoint(response.statusCode, String(decoding: data.prefix(300), as: UTF8.self))
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let expiresIn: Double
        let refreshToken: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case expiresIn = "expires_in"
            case refreshToken = "refresh_token"
        }

        func tokens(refreshToken: String, now: Date) -> OAuthTokens {
            OAuthTokens(accessToken: accessToken, refreshToken: refreshToken, expiresAt: now.addingTimeInterval(expiresIn))
        }
    }

    static func challenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded
    }

    private static func randomURLSafe(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes).base64URLEncoded
    }
}

private extension Data {
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// A generic-password Keychain item holding one small Codable value (OAuth tokens, the server token).
public struct KeychainItem<Value: Codable & Sendable>: Sendable {
    private let service: String
    private let account: String

    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func load() -> Value? {
        var result: CFTypeRef?
        let lookup = query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    public func save(_ value: Value?) {
        SecItemDelete(query as CFDictionary)
        guard let value, let data = try? JSONEncoder().encode(value) else { return }
        // Readable after the first unlock so token refresh works while playing in the background.
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
    }
}

public struct KeychainTokenStore: TokenStore {
    private let item: KeychainItem<OAuthTokens>

    public init(service: String) {
        item = KeychainItem(service: service, account: "google-oauth")
    }

    public func load() -> OAuthTokens? { item.load() }
    public func save(_ tokens: OAuthTokens?) { item.save(tokens) }
}
