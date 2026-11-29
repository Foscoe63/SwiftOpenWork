import XCTest
@testable import SwiftOpenWorkEngine
import SwiftOpenWorkCore

/// A URL protocol that can send a response in pieces, waiting between them for what the client posts back.
final class ScriptStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var head: ((URLRequest, Data) -> (Int, String))?
    nonisolated(unsafe) static var stream: ((URLRequest, Data, (Data) -> Void) -> Void)?
    nonisolated(unsafe) static var challenge: String?
    nonisolated(unsafe) static var seen: [(url: String, body: Data)] = []
    private static let lock = NSLock()
    static func record(_ url: String, _ body: Data) { lock.lock(); seen.append((url, body)); lock.unlock() }
    static func bodies() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return seen.compactMap { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] }
    }
    static func reset() { lock.lock(); seen = []; lock.unlock(); head = nil; stream = nil; challenge = nil }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: 4096); if n <= 0 { break }; data.append(buffer, count: n) }
        }
        Self.record(request.url!.absoluteString, data)
        // Off the loading thread: a response that waits for a reply must not hold up the reply's own request.
        let request = self.request
        DispatchQueue.global().async { [self] in
            let (status, type) = Self.head?(request, data) ?? (500, "text/plain")
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: Self.challenge.map { ["Content-Type": type, "WWW-Authenticate": $0] } ?? ["Content-Type": type])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            Self.stream?(request, data) { chunk in self.client?.urlProtocol(self, didLoad: chunk) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

final class MemoryOAuthStore: MCPOAuthStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: MCPOAuthRecord] = [:]
    private var clients: [String: MCPOAuthClient] = [:]
    func readClient(_ id: String) -> MCPOAuthClient? { lock.withLock { clients[id] } }
    func writeClient(_ id: String, _ client: MCPOAuthClient?) { lock.withLock { clients[id] = client } }
    func read(_ id: String) -> MCPOAuthRecord? { lock.withLock { records[id] } }
    func write(_ id: String, _ record: MCPOAuthRecord?) { lock.withLock { records[id] = record } }
}

final class MCPOAuthAndLegacyHTTPTests: XCTestCase {
    private func session(_ config: MCPServerConfig) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptStub.self]
        return URLSession(configuration: configuration)
    }

    // MARK: - SSE reader

    func testEventReaderSeesBlankLinesThatEndAnEvent() async throws {
        let text = "event: message\ndata: {\"a\":1}\n\n: keep-alive\n\ndata: one\ndata: two\r\n\r\ndata: tail"
        let stream = AsyncStream<UInt8> { c in for b in text.utf8 { c.yield(b) }; c.finish() }
        var events: [String] = []
        try await MCPModern.forEachEvent(in: stream) { events.append($0); return false }
        XCTAssertEqual(events, ["{\"a\":1}", "one\ntwo"])
    }

    // MARK: - OAuth pure helpers

    func testOnlyHttpsOrLocalHttpIsFollowed() {
        XCTAssertTrue(MCPOAuth.isSafe("https://auth.example.com/token"))
        XCTAssertTrue(MCPOAuth.isSafe("http://127.0.0.1:9000/token"))
        XCTAssertFalse(MCPOAuth.isSafe("http://auth.example.com/token"))
        XCTAssertFalse(MCPOAuth.isSafe("file:///etc/passwd"))
        XCTAssertFalse(MCPOAuth.isSafe("https://"))
    }

    func testChallengeAndAuthorizationURL() throws {
        let header = "Bearer realm=\"x\", resource_metadata=\"https://s.example/.well-known/oauth-protected-resource\", scope=\"read write\""
        XCTAssertEqual(MCPOAuth.challengeValue("resource_metadata", in: header), "https://s.example/.well-known/oauth-protected-resource")
        XCTAssertEqual(MCPOAuth.challengeValue("scope", in: header), "read write")
        XCTAssertNil(MCPOAuth.challengeValue("missing", in: header))
        let url = try XCTUnwrap(MCPOAuth.authorizationURL(
            endpoint: "https://a.example/authorize", clientId: "cid", redirect: "http://127.0.0.1:5/callback",
            challenge: "ch", state: "st", resource: "https://s.example/mcp", scope: ""
        ))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        XCTAssertEqual(value("code_challenge_method"), "S256")
        XCTAssertEqual(value("resource"), "https://s.example/mcp")
        XCTAssertEqual(value("response_type"), "code")
        XCTAssertNil(value("scope"), "an empty scope is left out")
    }

    func testPKCEVerifierIsURLSafe() {
        let token = MCPOAuth.randomToken(48)
        XCTAssertGreaterThanOrEqual(token.count, 43)
        XCTAssertNil(token.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        XCTAssertNotEqual(token, MCPOAuth.randomToken(48))
    }

    func testLoopbackParsesTheRedirect() {
        let ok = OAuthLoopback.parse("GET /callback?code=abc&state=xyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        XCTAssertEqual(ok?.code, "abc"); XCTAssertEqual(ok?.state, "xyz")
        let denied = OAuthLoopback.parse("GET /callback?error=access_denied&state=s HTTP/1.1\r\n\r\n")
        XCTAssertEqual(denied?.error, "access_denied")
        XCTAssertNil(OAuthLoopback.parse("GET /favicon.ico HTTP/1.1\r\n\r\n"))
        XCTAssertNil(OAuthLoopback.parse("POST /callback?code=a HTTP/1.1\r\n\r\n"))
    }

    // MARK: - Tokens

    private func signedInRecord(_ config: MCPServerConfig, expiresIn: Double) -> MCPOAuthRecord {
        MCPOAuthRecord(access: "old", refresh: "r1", expiresAt: Date().timeIntervalSince1970 + expiresIn, resource: config.url,
                       tokenEndpoint: "https://auth.example/token", clientId: "cid", clientSecret: "", scope: "", revocationEndpoint: "https://auth.example/revoke")
    }

    func testAnExpiringTokenIsRefreshedOnceForConcurrentCallers() async throws {
        ScriptStub.reset()
        ScriptStub.head = { _, _ in (200, "application/json") }
        ScriptStub.stream = { _, _, send in send(Data(#"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#.utf8)) }
        let config = MCPServerConfig(id: "o1", name: "o", transportType: .httpSse, url: "https://s.example/mcp")
        let store = MemoryOAuthStore()
        store.write("o1", signedInRecord(config, expiresIn: 5))
        let oauth = MCPOAuth(store: store, session: session(config))
        async let a = oauth.bearer(for: config)
        async let b = oauth.bearer(for: config)
        let (x, y) = await (a, b)
        XCTAssertEqual(x, "Bearer new"); XCTAssertEqual(y, "Bearer new")
        XCTAssertEqual(ScriptStub.seen.count, 1, "one refresh request, shared")
        let sent = String(decoding: ScriptStub.seen[0].body, as: UTF8.self)
        XCTAssertTrue(sent.contains("grant_type=refresh_token") && sent.contains("refresh_token=r1") && sent.contains("resource=https%3A%2F%2Fs.example%2Fmcp"))
        XCTAssertEqual(store.read("o1")?.refresh, "r2")
    }

    func testARevokedGrantSignsTheConnectorOut() async {
        ScriptStub.reset()
        ScriptStub.head = { _, _ in (400, "application/json") }
        ScriptStub.stream = { _, _, send in send(Data(#"{"error":"invalid_grant"}"#.utf8)) }
        let config = MCPServerConfig(id: "o2", name: "o", transportType: .httpSse, url: "https://s.example/mcp")
        let store = MemoryOAuthStore()
        store.write("o2", signedInRecord(config, expiresIn: -10))
        let oauth = MCPOAuth(store: store, session: session(config))
        let bearer = await oauth.bearer(for: config)
        XCTAssertNil(bearer)
        XCTAssertNil(store.read("o2"))
    }

    func testSigningOutRevokesTheGrantAtTheServer() async {
        ScriptStub.reset()
        ScriptStub.head = { _, _ in (200, "application/json") }
        ScriptStub.stream = { _, _, send in send(Data("{}".utf8)) }
        let config = MCPServerConfig(id: "o4", name: "o", transportType: .httpSse, url: "https://s.example/mcp")
        let store = MemoryOAuthStore()
        store.write("o4", signedInRecord(config, expiresIn: 3600))
        let oauth = MCPOAuth(store: store, session: session(config))
        await oauth.signOut(config)
        XCTAssertNil(store.read("o4"))
        let sent = ScriptStub.seen.map { String(decoding: $0.body, as: UTF8.self) }
        XCTAssertEqual(ScriptStub.seen.map(\.url), ["https://auth.example/revoke", "https://auth.example/revoke"])
        XCTAssertTrue(sent[0].contains("token=r1") && sent[0].contains("token_type_hint=refresh_token"))
        XCTAssertTrue(sent[1].contains("token=old"))
    }

    func testARefusedTokenIsRefreshedAndTheFirstRequestRetried() async throws {
        ScriptStub.reset()
        ScriptStub.head = { request, body in
            if request.url?.absoluteString == "https://auth.example/token" { return (200, "application/json") }
            let bearer = request.value(forHTTPHeaderField: "Authorization")
            return bearer == "Bearer fresh" ? (200, "application/json") : (401, "application/json")
        }
        ScriptStub.stream = { request, body, send in
            if request.url?.absoluteString == "https://auth.example/token" {
                send(Data(#"{"access_token":"fresh","refresh_token":"r2","expires_in":3600}"#.utf8)); return
            }
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            switch json["method"] as? String {
            case "server/discover":
                send(Data(#"{"jsonrpc":"2.0","id":\#(json["id"] ?? 0),"result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}"#.utf8))
            case "tools/list":
                send(Data(#"{"jsonrpc":"2.0","id":\#(json["id"] ?? 0),"result":{"tools":[{"name":"t","inputSchema":{"type":"object"}}]}}"#.utf8))
            default: break
            }
        }
        let config = MCPServerConfig(id: "o5", name: "o", transportType: .httpSse, url: "https://s.example/mcp")
        let store = MemoryOAuthStore()
        store.write("o5", signedInRecord(config, expiresIn: 3600)) // looks valid locally, but the server refuses "old"
        let http = MCPHTTPSession(config: config, urlSession: session(config), oauth: MCPOAuth(store: store, session: session(config)))
        let tools = try await http.start()
        await http.stop()
        XCTAssertEqual(tools.map(\.name), ["t"])
        XCTAssertEqual(store.read("o5")?.access, "fresh")
    }

    func testATokenForAnotherURLIsNotSent() async {
        let config = MCPServerConfig(id: "o3", name: "o", transportType: .httpSse, url: "https://s.example/mcp")
        let store = MemoryOAuthStore()
        var record = signedInRecord(config, expiresIn: 3600); record.resource = "https://other.example/mcp"
        store.write("o3", record)
        let oauth = MCPOAuth(store: store, session: session(config))
        let bearer = await oauth.bearer(for: config)
        XCTAssertNil(bearer)
    }

    // MARK: - Legacy HTTP: a question in the middle of a call

    func testLegacyHTTPServerCanAskAQuestionMidCall() async throws {
        MCPInput.setEnabled(true)
        defer { MCPInput.setEnabled(false) }
        ScriptStub.reset()
        ScriptStub.head = { _, body in
            let method = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["method"] as? String
            return method == "tools/call" ? (200, "text/event-stream") : (200, "application/json")
        }
        ScriptStub.stream = { _, body, send in
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            switch json["method"] as? String {
            case "initialize":
                send(Data(#"{"jsonrpc":"2.0","id":\#(json["id"] ?? 0),"result":{"protocolVersion":"2025-03-26","capabilities":{}}}"#.utf8))
            case "tools/list":
                send(Data(#"{"jsonrpc":"2.0","id":\#(json["id"] ?? 0),"result":{"tools":[{"name":"ask","inputSchema":{"type":"object"}}]}}"#.utf8))
            case "tools/call":
                let ask = #"{"jsonrpc":"2.0","id":900,"method":"elicitation/create","params":{"message":"Name?","requestedSchema":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}}}"#
                send(Data("data: \(ask)\n\n".utf8))
                // The call finishes only once the answer has been posted back.
                let deadline = Date().addingTimeInterval(10)
                while Date() < deadline {
                    if ScriptStub.bodies().contains(where: { ($0["id"] as? Int) == 900 && $0["result"] != nil }) { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                let done = #"{"jsonrpc":"2.0","id":\#(json["id"] ?? 0),"result":{"content":[{"type":"text","text":"Hello Ada"}]}}"#
                send(Data("data: \(done)\n\n".utf8))
            default: break
            }
        }
        let config = MCPServerConfig(id: "legacy-ask", name: "askme", transportType: .httpSse, url: "http://stub.test/mcp")
        let http = MCPHTTPSession(config: config, urlSession: session(config))
        // Server/discover is not understood by this server, so the session falls back to initialize.
        ScriptStub.head = { _, body in
            let method = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["method"] as? String
            if method == "server/discover" { return (404, "application/json") }
            return method == "tools/call" ? (200, "text/event-stream") : (200, "application/json")
        }
        _ = try await http.start()

        let answerer = Task { @MainActor in
            for _ in 0..<200 {
                if let request = MCPInputBroker.shared.pending.first {
                    MCPInputBroker.shared.resolveElicitation(id: request.id, action: "accept", content: ["name": "Ada"])
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        let text = try await http.callTool(name: "ask", arguments: [:])
        await answerer.value
        XCTAssertEqual(text, "Hello Ada")
        let reply = ScriptStub.bodies().first { ($0["id"] as? Int) == 900 }
        XCTAssertEqual((reply?["result"] as? [String: Any])?["action"] as? String, "accept")
        XCTAssertEqual(((reply?["result"] as? [String: Any])?["content"] as? [String: Any])?["name"] as? String, "Ada")
        let initialize = ScriptStub.bodies().first { ($0["method"] as? String) == "initialize" }
        
        XCTAssertNotNil((((initialize?["params"] as? [String: Any])?["capabilities"]) as? [String: Any])?["elicitation"], "the app now declares it can ask")
        await http.stop()
    }

    // MARK: - Hardening

    func testLegacyStreamingCallReportsAStepUpRequest() async throws {
        ScriptStub.reset()
        ScriptStub.head = { _, body in
            let method = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["method"] as? String
            if method == "server/discover" { return (404, "application/json") }
            if method == "tools/call" { ScriptStub.challenge = #"Bearer error="insufficient_scope", scope="write""#; return (403, "application/json") }
            ScriptStub.challenge = nil
            return (200, "application/json")
        }
        ScriptStub.stream = { _, body, send in
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            switch json["method"] as? String {
            case "initialize": send(Data(#"{"jsonrpc":"2.0","id":\#(json["id"] ?? 0),"result":{"protocolVersion":"2025-03-26","capabilities":{}}}"#.utf8))
            case "tools/list": send(Data(#"{"jsonrpc":"2.0","id":\#(json["id"] ?? 0),"result":{"tools":[{"name":"t","inputSchema":{"type":"object"}}]}}"#.utf8))
            default: break
            }
        }
        MCPInput.setEnabled(true); defer { MCPInput.setEnabled(false) }
        let config = MCPServerConfig(id: "o7", name: "o", transportType: .httpSse, url: "https://s.example/mcp")
        let store = MemoryOAuthStore()
        var record = signedInRecord(config, expiresIn: 3600); record.scope = "read"
        store.write("o7", record)
        let http = MCPHTTPSession(config: config, urlSession: session(config), oauth: MCPOAuth(store: store, session: session(config)))
        _ = try await http.start()
        do { _ = try await http.callTool(name: "t", arguments: [:]); XCTFail("expected a step-up error") }
        catch MCPHTTPError.insufficientScope { XCTAssertEqual(store.read("o7")?.wantedScope, "read write") }
        await http.stop()
    }

    func testResourceURLIsCanonical() {
        XCTAssertEqual(MCPOAuth.canonicalResource("HTTPS://Example.COM:443/mcp/?a=1#frag"), "https://example.com/mcp")
        XCTAssertEqual(MCPOAuth.canonicalResource("http://127.0.0.1:4701/mcp"), "http://127.0.0.1:4701/mcp")
        XCTAssertEqual(MCPOAuth.canonicalResource("https://example.com/"), "https://example.com")
        XCTAssertNil(MCPOAuth.canonicalResource("ftp://example.com/mcp"))
    }

    func testOAuthRequestsDoNotFollowRedirects() {
        XCTAssertTrue(MCPOAuth.noRedirectSession().delegate is NoRedirectDelegate)
    }

    func testIssuerComparisonAndScopeMerge() {
        XCTAssertTrue(MCPOAuth.sameIssuer("https://auth.example/", "HTTPS://auth.example"))
        XCTAssertFalse(MCPOAuth.sameIssuer("https://auth.example", "https://evil.example"))
        XCTAssertEqual(MCPOAuth.mergedScopes(["read"], ["read", "write"]), ["read", "write"])
    }

    func testLoopbackReadsTheIssuer() {
        XCTAssertEqual(OAuthLoopback.parse("GET /callback?code=a&state=b&iss=https%3A%2F%2Fauth.example HTTP/1.1\r\n\r\n")?.iss, "https://auth.example")
    }

    func testAStepUpRequestIsRememberedForTheNextSignIn() async {
        ScriptStub.reset()
        ScriptStub.head = { _, _ in (403, "application/json") }
        let config = MCPServerConfig(id: "o6", name: "o", transportType: .httpSse, url: "https://s.example/mcp")
        let store = MemoryOAuthStore()
        var record = signedInRecord(config, expiresIn: 3600); record.scope = "read"
        store.write("o6", record)
        let oauth = MCPOAuth(store: store, session: session(config))
        await oauth.noteRequiredScope(config, "write admin")
        XCTAssertEqual(store.read("o6")?.wantedScope, "read write admin")
    }

    /// Runs a whole sign-in against stubbed servers, answering the browser step with `callback(redirect, state)`.
    private func runSignIn(
        metadata: [String: Any], store: MemoryOAuthStore, callbackQuery: @escaping @Sendable (String) -> String
    ) async throws {
        ScriptStub.reset()
        let meta = (try? JSONSerialization.data(withJSONObject: metadata)) ?? Data()
        ScriptStub.head = { request, _ in
            let url = request.url!.absoluteString
            if url == "https://s.example/mcp" { return (401, "application/json") }
            return (200, "application/json")
        }
        ScriptStub.stream = { request, _, send in
            let url = request.url!.absoluteString
            if url.contains("oauth-protected-resource") { send(Data(#"{"authorization_servers":["https://auth.example"]}"#.utf8)) }
            else if url.contains("oauth-authorization-server") { send(meta) }
            else if url == "https://auth.example/register" { send(Data(#"{"client_id":"registered"}"#.utf8)) }
            else if url == "https://auth.example/token" { send(Data(#"{"access_token":"tok","refresh_token":"r","expires_in":3600}"#.utf8)) }
        }
        let config = MCPServerConfig(id: "o7", name: "o", transportType: .httpSse, url: "https://s.example/mcp")
        let oauth = MCPOAuth(store: store, session: session(config))
        try await oauth.signIn(config, timeout: 10) { authURL in
            let items = URLComponents(url: authURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let redirect = items.first { $0.name == "redirect_uri" }?.value ?? ""
            let state = items.first { $0.name == "state" }?.value ?? ""
            guard let url = URL(string: redirect + "?" + callbackQuery(state)) else { return false }
            Task.detached { _ = try? await URLSession(configuration: .ephemeral).data(from: url) }
            return true
        }
    }

    func testSignInRefusesAResponseFromAnotherIssuer() async {
        let meta: [String: Any] = ["issuer": "https://auth.example", "authorization_endpoint": "https://auth.example/authorize",
                                   "token_endpoint": "https://auth.example/token", "registration_endpoint": "https://auth.example/register"]
        let store = MemoryOAuthStore()
        do {
            try await runSignIn(metadata: meta, store: store) { "code=c&state=\($0)&iss=https%3A%2F%2Fevil.example" }
            XCTFail("a response from another issuer must be refused")
        } catch MCPOAuthError.issuerMismatch {
            XCTAssertNil(store.read("o7"))
        } catch { XCTFail("\(error)") }
    }

    func testSignInRequiresIssuerWhenTheServerSaysItAlwaysSendsOne() async {
        let meta: [String: Any] = ["issuer": "https://auth.example", "authorization_endpoint": "https://auth.example/authorize",
                                   "token_endpoint": "https://auth.example/token", "registration_endpoint": "https://auth.example/register",
                                   "authorization_response_iss_parameter_supported": true]
        do {
            try await runSignIn(metadata: meta, store: MemoryOAuthStore()) { "code=c&state=\($0)" }
            XCTFail("a missing issuer must be refused")
        } catch MCPOAuthError.issuerMismatch {
        } catch { XCTFail("\(error)") }
    }

    func testSignInSucceedsAndKeepsTheRegisteredClientForNextTime() async throws {
        let meta: [String: Any] = ["issuer": "https://auth.example", "authorization_endpoint": "https://auth.example/authorize",
                                   "token_endpoint": "https://auth.example/token", "registration_endpoint": "https://auth.example/register"]
        let store = MemoryOAuthStore()
        try await runSignIn(metadata: meta, store: store) { "code=c&state=\($0)&iss=https%3A%2F%2Fauth.example" }
        XCTAssertEqual(store.read("o7")?.access, "tok")
        XCTAssertEqual(store.readClient("o7")?.clientId, "registered")
        XCTAssertTrue(ScriptStub.seen.contains { $0.url == "https://auth.example/register" })
        // Signed out, then in again: the same client is reused, nothing is registered a second time.
        store.write("o7", nil)
        try await runSignIn(metadata: meta, store: store) { "code=c&state=\($0)&iss=https%3A%2F%2Fauth.example" }
        XCTAssertFalse(ScriptStub.seen.contains { $0.url == "https://auth.example/register" }, "the saved client was reused")
    }
}
