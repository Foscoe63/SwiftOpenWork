import CryptoKit
import Foundation
import Network
import SwiftOpenWorkCore
import SwiftOpenWorkStorage

/// OAuth for remote (HTTP) MCP connectors, following the MCP authorization flow: a 401 points at the
/// server's protected-resource metadata, which names an authorization server; the app registers
/// itself there (dynamic client registration, or a client ID given in `MCP_OAUTH_CLIENT_ID`), signs
/// the person in through their browser with PKCE and a loopback redirect, and keeps the tokens in the
/// Keychain so the connector can send and refresh them. Tokens are bound to the connector's URL.

public struct MCPOAuthRecord: Codable, Equatable, Sendable {
    public var access: String
    public var refresh: String
    /// Seconds since 1970 when the access token expires; 0 when the server did not say.
    public var expiresAt: Double
    public var resource: String
    public var tokenEndpoint: String
    public var clientId: String
    public var clientSecret: String
    public var scope: String
    /// Where to revoke the grant on sign-out (RFC 7009); absent when the server has none.
    public var revocationEndpoint: String?
    /// Scopes this connector needs, including ones a server later asked for with `insufficient_scope`; the next sign-in requests all of them.
    public var wantedScope: String?
}

/// The app's identity at one authorization server, kept across sign-outs so it is not registered again each time.
public struct MCPOAuthClient: Codable, Equatable, Sendable {
    public var issuer: String
    public var clientId: String
    public var clientSecret: String
}

public protocol MCPOAuthStoring: Sendable {
    func read(_ connectorId: String) -> MCPOAuthRecord?
    func write(_ connectorId: String, _ record: MCPOAuthRecord?)
    func readClient(_ connectorId: String) -> MCPOAuthClient?
    func writeClient(_ connectorId: String, _ client: MCPOAuthClient?)
}

public extension MCPOAuthStoring {
    func readClient(_ connectorId: String) -> MCPOAuthClient? { nil }
    func writeClient(_ connectorId: String, _ client: MCPOAuthClient?) {}
}

public struct KeychainOAuthStore: MCPOAuthStoring {
    public init() {}
    private func key(_ id: String) -> String { "mcp_oauth_\(id)" }
    public func read(_ connectorId: String) -> MCPOAuthRecord? {
        guard let text = KeychainManager.shared.getSecret(forKey: key(connectorId)), let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(MCPOAuthRecord.self, from: data)
    }
    public func readClient(_ connectorId: String) -> MCPOAuthClient? {
        guard let text = KeychainManager.shared.getSecret(forKey: "mcp_oauth_client_\(connectorId)"), let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(MCPOAuthClient.self, from: data)
    }
    public func writeClient(_ connectorId: String, _ client: MCPOAuthClient?) {
        let key = "mcp_oauth_client_\(connectorId)"
        guard let client, let data = try? JSONEncoder().encode(client), let text = String(data: data, encoding: .utf8) else {
            KeychainManager.shared.deleteSecret(forKey: key)
            return
        }
        KeychainManager.shared.saveSecret(text, forKey: key)
    }
    public func write(_ connectorId: String, _ record: MCPOAuthRecord?) {
        guard let record, let data = try? JSONEncoder().encode(record), let text = String(data: data, encoding: .utf8) else {
            KeychainManager.shared.deleteSecret(forKey: key(connectorId))
            return
        }
        KeychainManager.shared.saveSecret(text, forKey: key(connectorId))
    }
}

public enum MCPOAuthError: LocalizedError {
    case notRemote, unsafeURL, unreachable(String), notNeeded(Int), noRegistration
    case couldNotOpenBrowser, listener(String), denied(String), timeout, cancelled, token(String), issuerMismatch

    public var errorDescription: String? {
        switch self {
        case .notRemote: return "Only remote (URL) connectors sign in with OAuth."
        case .unsafeURL: return "The connector's sign-in server gave an unsafe address (only https, or http on this Mac, is followed)."
        case .unreachable(let why): return "Could not reach the connector: \(why)"
        case .notNeeded(let status): return status < 300 ? "This connector does not ask for a sign-in." : "The connector answered HTTP \(status), not a sign-in request."
        case .noRegistration:
            return "This server does not let apps register themselves. Create an OAuth app there (redirect URI http://127.0.0.1) and put its client ID in the connector's environment as MCP_OAUTH_CLIENT_ID."
        case .couldNotOpenBrowser: return "Could not open the browser."
        case .listener(let why): return "Could not start the local sign-in listener: \(why)"
        case .denied(let why): return why
        case .timeout: return "Sign-in timed out."
        case .cancelled: return "Sign-in was cancelled."
        case .token(let why): return why
        case .issuerMismatch: return "The sign-in response came from a different authorization server than expected, so it was ignored."
        }
    }
}

public actor MCPOAuth {
    public static let shared = MCPOAuth()

    private let store: MCPOAuthStoring
    private let session: URLSession
    private var refreshing: [String: Task<MCPOAuthRecord?, Never>] = [:]
    private var cancels: [String: @Sendable () -> Void] = [:]

    public init(store: MCPOAuthStoring = KeychainOAuthStore(), session: URLSession = MCPOAuth.noRedirectSession()) {
        self.store = store
        self.session = session
    }

    /// OAuth traffic never follows a redirect: a server must not be able to send the app on to an address the
    /// safety check did not see.
    public static func noRedirectSession() -> URLSession {
        URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    // MARK: - Tokens

    private func record(for config: MCPServerConfig) -> MCPOAuthRecord? {
        guard let record = store.read(config.id), !record.access.isEmpty, record.resource == config.url else { return nil }
        return record
    }

    public func isSignedIn(_ config: MCPServerConfig) -> Bool { record(for: config) != nil }

    /// A valid `Authorization` header value for this connector, refreshing an expiring token first.
    public func bearer(for config: MCPServerConfig) async -> String? {
        guard var current = record(for: config) else { return nil }
        if current.expiresAt > 0, current.expiresAt - 60 < Date().timeIntervalSince1970 {
            guard let fresh = await refresh(config) else { return nil }
            current = fresh
        }
        return "Bearer \(current.access)"
    }

    /// One refresh at a time per connector. A revoked grant signs the connector out.
    @discardableResult
    public func refresh(_ config: MCPServerConfig) async -> MCPOAuthRecord? {
        if let running = refreshing[config.id] { return await running.value }
        let task = Task<MCPOAuthRecord?, Never> { [store, session] in
            guard let old = store.read(config.id), old.resource == config.url, !old.refresh.isEmpty else {
                store.write(config.id, nil)
                return nil
            }
            do {
                let json = try await Self.tokenCall(session, old.tokenEndpoint, [
                    "grant_type": "refresh_token", "refresh_token": old.refresh, "client_id": old.clientId,
                    "client_secret": old.clientSecret, "resource": Self.canonicalResource(old.resource) ?? old.resource,
                ])
                let updated = Self.updated(old, with: json)
                store.write(config.id, updated)
                return updated
            } catch MCPOAuthError.token(let why) where why.contains("invalid_grant") {
                store.write(config.id, nil)
                return nil
            } catch {
                return nil
            }
        }
        refreshing[config.id] = task
        let result = await task.value
        refreshing[config.id] = nil
        return result
    }

    /// Forgets the tokens, and asks the server to revoke them (best effort: signing out never waits on the network for long).
    public func signOut(_ config: MCPServerConfig) async {
        let old = store.read(config.id)
        store.write(config.id, nil)
        guard let old, let endpoint = old.revocationEndpoint, Self.isSafe(endpoint), let url = URL(string: endpoint) else { return }
        for (token, hint) in [(old.refresh, "refresh_token"), (old.access, "access_token")] where !token.isEmpty {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let fields = ["token": token, "token_type_hint": hint, "client_id": old.clientId, "client_secret": old.clientSecret].filter { !$0.value.isEmpty }
            request.httpBody = fields.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
                .joined(separator: "&").data(using: .utf8)
            _ = try? await session.data(for: request)
        }
    }

    public func cancel(_ config: MCPServerConfig) {
        cancels[config.id]?()
    }

    // MARK: - Sign in

    /// Signs a connector in. `open` shows the authorization page (the system browser in the app).
    public func signIn(_ config: MCPServerConfig, timeout: TimeInterval = 300, open: @Sendable (URL) async -> Bool) async throws {
        guard !config.url.isEmpty, URL(string: config.url) != nil else { throw MCPOAuthError.notRemote }
        guard Self.isSafe(config.url) else { throw MCPOAuthError.unsafeURL }
        cancel(config)
        let prior = store.read(config.id)?.wantedScope ?? ""
        let resource = Self.canonicalResource(config.url) ?? config.url

        // The server says it wants a sign-in by answering 401.
        var probe = URLRequest(url: URL(string: config.url)!)
        probe.httpMethod = "POST"
        probe.timeoutInterval = 15
        probe.setValue("application/json", forHTTPHeaderField: "Content-Type")
        probe.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        probe.httpBody = try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2024-11-05", "capabilities": [String: Any](), "clientInfo": ["name": "SwiftOpenWork", "version": "1.0.0"]],
        ])
        let status: Int, challenge: String?
        do {
            let (_, response) = try await session.data(for: probe)
            let http = response as? HTTPURLResponse
            status = http?.statusCode ?? 0
            challenge = http?.value(forHTTPHeaderField: "WWW-Authenticate")
        } catch {
            throw MCPOAuthError.unreachable(error.localizedDescription)
        }
        guard status == 401 || status == 403 else { throw MCPOAuthError.notNeeded(status) }

        let found = await discover(url: config.url, challenge: challenge)
        guard Self.isSafe(found.authorizationEndpoint), Self.isSafe(found.tokenEndpoint) else { throw MCPOAuthError.unsafeURL }

        let receiver = OAuthLoopback()
        let port: UInt16
        do { port = try await receiver.start() } catch { throw MCPOAuthError.listener(error.localizedDescription) }
        let redirect = "http://127.0.0.1:\(port)/callback"
        cancels[config.id] = { receiver.stop() }
        defer { receiver.stop(); cancels[config.id] = nil }

        // Who this app is to the server: a client ID the person supplied, else dynamic registration.
        // Order: one the person supplied; one already registered at this same authorization server; a client
        // metadata document (when the server accepts one and a document URL is configured); dynamic registration.
        let issuer = found.issuer ?? Self.origin(of: found.authorizationEndpoint)
        var client: (id: String, secret: String)?
        var reused = false
        if let id = config.env["MCP_OAUTH_CLIENT_ID"], !id.isEmpty {
            client = (id, config.env["MCP_OAUTH_CLIENT_SECRET"] ?? "")
        } else if let saved = store.readClient(config.id), Self.sameIssuer(saved.issuer, issuer) {
            client = (saved.clientId, saved.clientSecret); reused = true
        } else if found.supportsClientMetadataDocument, let document = config.env["MCP_OAUTH_CLIENT_METADATA_URL"], Self.isSafe(document), document.hasPrefix("https://") {
            client = (document, "")
        } else if let endpoint = found.registrationEndpoint, Self.isSafe(endpoint) {
            client = await register(endpoint: endpoint, redirect: redirect)
            if let client { store.writeClient(config.id, MCPOAuthClient(issuer: issuer, clientId: client.id, clientSecret: client.secret)) }
        }
        guard let client else { throw MCPOAuthError.noRegistration }
        let scope = Self.mergedScopes(Self.splitScope(prior), Self.splitScope(found.scope)).joined(separator: " ")

        let verifier = Self.randomToken(48), state = Self.randomToken(16)
        let challengeCode = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        guard let authURL = Self.authorizationURL(
            endpoint: found.authorizationEndpoint, clientId: client.id, redirect: redirect,
            challenge: challengeCode, state: state, resource: resource, scope: scope
        ) else { throw MCPOAuthError.unsafeURL }
        guard await open(authURL) else { throw MCPOAuthError.couldNotOpenBrowser }

        let callback = try await receiver.waitForCallback(timeout: timeout)
        guard callback.state == state else { throw MCPOAuthError.denied("The response did not match this sign-in. Try again.") }
        if let error = callback.error {
            if reused { store.writeClient(config.id, nil) } // the server did not accept the saved client: register again next time
            throw MCPOAuthError.denied(error)
        }
        // RFC 9207: the response says which authorization server sent it. A different one is refused, and so is a
        // missing one when the server said it always sends it.
        if let iss = callback.iss {
            guard Self.sameIssuer(iss, issuer) else { throw MCPOAuthError.issuerMismatch }
        } else if found.requiresIssuerParameter {
            throw MCPOAuthError.issuerMismatch
        }
        guard let code = callback.code else { throw MCPOAuthError.denied("No code was returned.") }

        let json = try await Self.tokenCall(session, found.tokenEndpoint, [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "client_id": client.id,
            "client_secret": client.secret, "code_verifier": verifier, "resource": resource,
        ])
        let fresh = MCPOAuthRecord(
            access: "", refresh: "", expiresAt: 0, resource: config.url, tokenEndpoint: found.tokenEndpoint,
            clientId: client.id, clientSecret: client.secret, scope: "", revocationEndpoint: found.revocationEndpoint,
            wantedScope: scope
        )
        store.write(config.id, Self.updated(fresh, with: json))
    }

    // MARK: - Discovery and registration

    struct Discovery {
        var authorizationEndpoint: String
        var tokenEndpoint: String
        var registrationEndpoint: String?
        var revocationEndpoint: String?
        var scope: String
        var issuer: String?
        var requiresIssuerParameter = false
        var supportsClientMetadataDocument = false
    }

    func discover(url: String, challenge: String?) async -> Discovery {
        let resource = URL(string: url)!
        let origin = "\(resource.scheme ?? "https")://\(resource.host ?? "")" + (resource.port.map { ":\($0)" } ?? "")
        let tail = resource.path == "/" ? "" : resource.path
        var candidates = [String]()
        if let named = Self.challengeValue("resource_metadata", in: challenge) { candidates.append(named) }
        candidates += ["\(origin)/.well-known/oauth-protected-resource\(tail)", "\(origin)/.well-known/oauth-protected-resource"]
        var resourceMeta: [String: Any]?
        for candidate in candidates { if let json = await getJSON(candidate) { resourceMeta = json; break } }

        let issuer = (resourceMeta?["authorization_servers"] as? [String])?.first ?? origin
        let issuerURL = URL(string: issuer) ?? resource
        let issuerOrigin = "\(issuerURL.scheme ?? "https")://\(issuerURL.host ?? "")" + (issuerURL.port.map { ":\($0)" } ?? "")
        let issuerTail = issuerURL.path == "/" ? "" : issuerURL.path
        var meta: [String: Any]?
        for candidate in [
            "\(issuerOrigin)/.well-known/oauth-authorization-server\(issuerTail)",
            "\(issuerOrigin)/.well-known/openid-configuration\(issuerTail)",
            "\(issuerOrigin)/.well-known/oauth-authorization-server",
        ] {
            if let json = await getJSON(candidate), json["authorization_endpoint"] != nil, json["token_endpoint"] != nil { meta = json; break }
        }
        let scope = Self.challengeValue("scope", in: challenge)
            ?? (resourceMeta?["scopes_supported"] as? [String])?.joined(separator: " ") ?? ""
        // Servers that predate the metadata documents use these paths.
        return Discovery(
            authorizationEndpoint: meta?["authorization_endpoint"] as? String ?? "\(issuerOrigin)/authorize",
            tokenEndpoint: meta?["token_endpoint"] as? String ?? "\(issuerOrigin)/token",
            registrationEndpoint: meta == nil ? "\(issuerOrigin)/register" : meta?["registration_endpoint"] as? String,
            revocationEndpoint: meta?["revocation_endpoint"] as? String,
            scope: scope,
            issuer: meta?["issuer"] as? String,
            requiresIssuerParameter: (meta?["authorization_response_iss_parameter_supported"] as? Bool) == true,
            supportsClientMetadataDocument: (meta?["client_id_metadata_document_supported"] as? Bool) == true
        )
    }

    private func getJSON(_ urlString: String) async -> [String: Any]? {
        guard Self.isSafe(urlString), let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func register(endpoint: String, redirect: String) async -> (id: String, secret: String)? {
        guard let url = URL(string: endpoint) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "client_name": "SwiftOpenWork", "redirect_uris": [redirect],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ])
        guard let (data, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = json["client_id"] as? String else { return nil }
        return (id, json["client_secret"] as? String ?? "")
    }

    // MARK: - Pure helpers (tested without a network)

    /// Only https, or http on this Mac, is followed: a remote server cannot send the app to a private address.
    static func isSafe(_ string: String) -> Bool {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(), !(url.host ?? "").isEmpty else { return false }
        if scheme == "https" { return true }
        return scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(url.host?.lowercased() ?? "")
    }

    /// The resource URL as an authorization server compares it (RFC 8707): lower-case scheme and host, no default
    /// port, no query or fragment, no trailing slash on a path.
    public static func canonicalResource(_ raw: String) -> String? {
        guard var parts = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        parts.scheme = scheme; parts.host = host
        parts.fragment = nil; parts.query = nil; parts.user = nil; parts.password = nil
        if let port = parts.port, (scheme == "http" && port == 80) || (scheme == "https" && port == 443) { parts.port = nil }
        if parts.path.count > 1, parts.path.hasSuffix("/") { parts.path.removeLast() }
        if parts.path == "/" { parts.path = "" }
        return parts.string
    }

    static func origin(of urlString: String) -> String {
        guard let url = URL(string: urlString), let scheme = url.scheme, let host = url.host else { return urlString }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    }

    static func sameIssuer(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String { var t = s.trimmingCharacters(in: .whitespaces); while t.hasSuffix("/") { t.removeLast() }; return t.lowercased() }
        return norm(a) == norm(b)
    }

    static func splitScope(_ scope: String) -> [String] { scope.split(whereSeparator: \.isWhitespace).map(String.init) }

    /// The scopes already wanted plus the ones asked for, in first-seen order, so a step-up never drops access.
    static func mergedScopes(_ current: [String], _ required: [String]) -> [String] {
        var seen = Set<String>()
        return (current + required).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// A server answered 403 `insufficient_scope`: remember the scopes it wants, so the next sign-in asks for them too.
    public func noteRequiredScope(_ config: MCPServerConfig, _ scope: String) {
        guard var record = store.read(config.id), record.resource == config.url else { return }
        record.wantedScope = Self.mergedScopes(Self.splitScope(record.wantedScope ?? record.scope), Self.splitScope(scope)).joined(separator: " ")
        store.write(config.id, record)
    }

    /// `key="value"` from a `WWW-Authenticate` header.
    static func challengeValue(_ key: String, in header: String?) -> String? {
        guard let header, let range = header.range(of: "\(key)=\"") else { return nil }
        let rest = header[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[rest.startIndex..<end])
    }

    static func authorizationURL(
        endpoint: String, clientId: String, redirect: String, challenge: String, state: String, resource: String, scope: String
    ) -> URL? {
        guard var components = URLComponents(string: endpoint) else { return nil }
        var items = components.queryItems ?? []
        for (name, value) in [
            ("response_type", "code"), ("client_id", clientId), ("redirect_uri", redirect), ("code_challenge", challenge),
            ("code_challenge_method", "S256"), ("state", state), ("resource", resource), ("scope", scope),
        ] where !value.isEmpty { items.append(URLQueryItem(name: name, value: value)) }
        components.queryItems = items
        return components.url
    }

    static func randomToken(_ bytes: Int) -> String {
        var data = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, data.count, &data)
        return base64URL(Data(data))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func updated(_ old: MCPOAuthRecord, with json: [String: Any]) -> MCPOAuthRecord {
        var next = old
        next.access = json["access_token"] as? String ?? old.access
        next.refresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? old.refresh
        if let seconds = (json["expires_in"] as? NSNumber)?.doubleValue ?? (json["expires_in"] as? String).flatMap(Double.init), seconds > 0 {
            next.expiresAt = Date().timeIntervalSince1970 + seconds
        } else {
            next.expiresAt = 0
        }
        next.scope = json["scope"] as? String ?? old.scope
        return next
    }

    static func tokenCall(_ session: URLSession, _ endpoint: String, _ fields: [String: String]) async throws -> [String: Any] {
        guard isSafe(endpoint), let url = URL(string: endpoint) else { throw MCPOAuthError.unsafeURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = fields.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        let json = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 || (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
              json["access_token"] is String else {
            throw MCPOAuthError.token((json["error_description"] as? String) ?? (json["error"] as? String) ?? "The token request failed.")
        }
        return json
    }
}

// MARK: - Loopback receiver

/// A one-shot HTTP listener on a free loopback port that receives the browser's redirect.
final class OAuthLoopback: @unchecked Sendable {
    struct Callback {
        var code: String?
        var state: String?
        var error: String?
        var iss: String?
    }

    private let lock = NSLock()
    private var listener: NWListener?
    private var waiter: CheckedContinuation<Callback, Error>?
    private var arrived: Callback?
    private var stopped = false

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        lock.withLock { self.listener = listener }
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let once = ResumeOnce(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): once.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
    }

    func waitForCallback(timeout: TimeInterval) async throws -> Callback {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Callback, Error>) in
            let immediate: Callback? = lock.withLock {
                if let arrived { return arrived }
                if stopped { return nil }
                waiter = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate); return }
            if lock.withLock({ stopped }) { continuation.resume(throwing: MCPOAuthError.cancelled); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(.failure(MCPOAuthError.timeout)) }
        }
    }

    func stop() {
        let pending: CheckedContinuation<Callback, Error>? = lock.withLock {
            stopped = true
            let w = waiter; waiter = nil
            listener?.cancel(); listener = nil
            return w
        }
        pending?.resume(throwing: MCPOAuthError.cancelled)
    }

    private func finish(_ result: Result<Callback, Error>) {
        let pending: CheckedContinuation<Callback, Error>? = lock.withLock {
            if case .success(let callback) = result, waiter == nil { arrived = callback }
            let w = waiter; waiter = nil
            return w
        }
        pending?.resume(with: result)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, _ in
            defer { connection.cancel() }
            guard let self, let data, let request = String(data: data, encoding: .utf8),
                  let callback = Self.parse(request) else {
                let response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in })
                return
            }
            let ok = callback.error == nil && callback.code != nil
            let page = "<!doctype html><meta charset=\"utf-8\"><title>SwiftOpenWork</title><body style=\"font:16px -apple-system,sans-serif;text-align:center;padding:60px\"><h2>\(ok ? "You're signed in" : "Sign-in was not completed")</h2><p>You can close this tab and return to SwiftOpenWork.</p>"
            let body = page.data(using: .utf8) ?? Data()
            let head = "HTTP/1.1 \(ok ? 200 : 400) OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: (head.data(using: .utf8) ?? Data()) + body, completion: .contentProcessed { _ in })
            self.finish(.success(callback))
        }
    }

    /// The query of a `GET /callback?...` request line.
    static func parse(_ request: String) -> Callback? {
        guard let line = request.components(separatedBy: "\r\n").first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET", let components = URLComponents(string: String(parts[1])), components.path == "/callback" else { return nil }
        func value(_ name: String) -> String? { components.queryItems?.first { $0.name == name }?.value }
        return Callback(code: value("code"), state: value("state"), error: value("error_description") ?? value("error"), iss: value("iss"))
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let continuation: CheckedContinuation<UInt16, Error>
    init(_ continuation: CheckedContinuation<UInt16, Error>) { self.continuation = continuation }
    func resume(returning value: UInt16) { lock.withLock { guard !done else { return }; done = true; continuation.resume(returning: value) } }
    func resume(throwing error: Error) { lock.withLock { guard !done else { return }; done = true; continuation.resume(throwing: error) } }
}

/// Refuses every redirect, so OAuth requests stay on the address that was checked.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
