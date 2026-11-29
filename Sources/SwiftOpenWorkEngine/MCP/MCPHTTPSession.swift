import Foundation
import SwiftOpenWorkCore

public enum MCPHTTPError: LocalizedError {
    case badURL(String)
    case auth(hadCredentials: Bool)
    case http(Int, String)
    case rpc(String)
    case malformed(String)
    case sessionExpired
    case headerMismatch
    case insufficientScope

    public var errorDescription: String? {
        switch self {
        case .badURL(let url):
            return "Missing or invalid URL for HTTP MCP server: \(url)"
        case .auth(let hadCredentials):
            return hadCredentials
                ? "That server rejected the token — check it is current and has the right scope."
                : "That server needs you to sign in. Use Sign in in the connector's settings, or paste an access token in headers/env."
        case .http(let code, let body):
            if code == 404 || code == 405 {
                return "HTTP \(code) from the server. It may only speak the older SSE transport, which is not supported; use a Streamable HTTP URL."
                    + (body.isEmpty ? "" : " (\(body))")
            }
            return "HTTP \(code) from the server" + (body.isEmpty ? "." : ": \(body)")
        case .rpc(let message):
            return message
        case .malformed(let what):
            return "Unexpected response from the server: \(what)"
        case .sessionExpired:
            return "The server's session expired."
        case .headerMismatch:
            return "The server rejected the request headers (they did not match the request body)."
        case .insufficientScope:
            return "That server needs permissions you have not granted yet. Choose Sign in again in the connector's settings to approve them."
        }
    }
}

/// One MCP server reached over Streamable HTTP.
///
/// The earlier HTTP path sent a bare `tools/list` with no `initialize` handshake and no session
/// id, could not read a reply sent as `text/event-stream`, sent the server's `env` values as HTTP
/// headers, and ignored `isError`. Servers that follow the specification refused all of that.
/// This does what the specification asks: initialize, remember `Mcp-Session-Id`, accept a JSON or
/// SSE reply, page through `tools/list`, and reconnect once if the session has expired.
public actor MCPHTTPSession {
    public let config: MCPServerConfig

    private var sessionId: String?
    private var protocolVersion = "2025-03-26"
    /// The server's own guidance for the model, from its `initialize` result.
    public private(set) var serverInstructions: String?
    private var initialized = false
    private var nextId = 1
    /// True once the server has answered `server/discover`: no handshake, no session, `_meta` on every request.
    public private(set) var isModern = false
    private var toolSchemas: [String: [String: Any]] = [:]
    private var onToolsChanged: (@Sendable () -> Void)?
    private var listenTask: Task<Void, Never>?
    private let urlSession: URLSession
    private let oauth: MCPOAuth

    public init(config: MCPServerConfig, urlSession: URLSession? = nil, oauth: MCPOAuth = .shared) {
        self.config = config
        self.oauth = oauth
        if let urlSession {
            self.urlSession = urlSession
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            self.urlSession = URLSession(configuration: configuration)
        }
    }

    // MARK: - Lifecycle

    @discardableResult
    public func start() async throws -> [MCPToolDefinition] {
        do {
            try await negotiate()
        } catch is MCPModern.LegacyServer {
            isModern = false
            try await initialize()
        }
        let tools = try await listTools()
        if isModern { startListening() }
        return tools
    }

    public func setToolsChanged(_ handler: @escaping @Sendable () -> Void) {
        onToolsChanged = handler
    }

    /// Ask a stateless server what it supports. Anything that is not a modern answer means an older
    /// server, which the caller then talks to with `initialize`.
    private func negotiate() async throws {
        isModern = true
        let id = takeId()
        let data: Data, http: HTTPURLResponse
        do {
            (data, http) = try await post(
                ["jsonrpc": "2.0", "id": id, "method": "server/discover", "params": ["_meta": MCPModern.meta()]],
                timeout: 20
            )
        } catch MCPHTTPError.http(let status, _) where MCPModern.shouldFallBack(status: status, errorCode: lastErrorCode) {
            throw MCPModern.LegacyServer()
        }
        let message = try Self.extractResponse(data: data, contentType: http.value(forHTTPHeaderField: "Content-Type"), id: id)
        if let error = message["error"] as? [String: Any] {
            let code = error["code"] as? Int
            if code == MCPModern.unsupportedVersion {
                // The server names the versions it does speak; if ours is not among them it is an older server.
                throw MCPModern.LegacyServer()
            }
            if MCPModern.isModernError(code) {
                throw MCPHTTPError.rpc("MCP discover failed: \(error["message"] as? String ?? "\(error)")")
            }
            throw MCPModern.LegacyServer()
        }
        guard let result = message["result"] as? [String: Any], let found = MCPModern.parseDiscover(result) else {
            throw MCPModern.LegacyServer()
        }
        protocolVersion = MCPModern.version
        serverInstructions = found.instructions
        initialized = true
    }

    public func stop() async {
        listenTask?.cancel()
        listenTask = nil
        guard !isModern, let sessionId, let url = URL(string: config.url) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 3
        applyHeaders(to: &request)
        request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        _ = try? await urlSession.data(for: request)
        self.sessionId = nil
        initialized = false
    }

    private func initialize() async throws {
        sessionId = nil
        initialized = false
        let params: [String: Any] = [
            "protocolVersion": protocolVersion,
            "capabilities": MCPInput.currentCapabilities(),
            "clientInfo": ["name": "SwiftOpenWork", "version": "1.0.0"],
        ]
        let id = takeId()
        let (data, http) = try await post(
            ["jsonrpc": "2.0", "id": id, "method": "initialize", "params": params], timeout: 20
        )
        let message = try Self.extractResponse(data: data, contentType: http.value(forHTTPHeaderField: "Content-Type"), id: id)
        if let error = message["error"] as? [String: Any] {
            throw MCPHTTPError.rpc("MCP initialize failed: \(error["message"] as? String ?? "\(error)")")
        }
        if let result = message["result"] as? [String: Any] {
            if let version = result["protocolVersion"] as? String { protocolVersion = version }
            serverInstructions = result["instructions"] as? String
        }
        sessionId = http.value(forHTTPHeaderField: "Mcp-Session-Id")
        initialized = true
        _ = try? await post(["jsonrpc": "2.0", "method": "notifications/initialized"], timeout: 10)
    }

    // MARK: - Requests

    public func listTools() async throws -> [MCPToolDefinition] {
        var tools: [MCPToolDefinition] = []
        var cursor: String?
        var pages = 0
        repeat {
            var params: [String: Any] = [:]
            if let cursor { params["cursor"] = cursor }
            let result = try await request("tools/list", params: params, timeout: 20)
            for entry in (result["tools"] as? [[String: Any]]) ?? [] {
                tools.append(MCPToolDefinition.fromToolsListEntry(entry))
                if let name = entry["name"] as? String, let schema = entry["inputSchema"] as? [String: Any] {
                    toolSchemas[name] = schema
                }
            }
            cursor = (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            pages += 1
        } while cursor != nil && pages < 20
        return isModern ? MCPModern.usable(tools) : tools
    }

    /// The text the model should see, or an "Error: …" string when the tool reported `isError`.
    public func callTool(name: String, arguments: sending [String: Any]) async throws -> String {
        let base: [String: Any] = ["name": name, "arguments": arguments]
        let context = MCPInputContext()
        var params = base
        var finished: [String: Any]?
        for _ in 0..<8 {
            let reply = try await request("tools/call", params: params, timeout: 120, context: context)
            guard (reply["resultType"] as? String) == "input_required", isModern else { finished = reply; break }
            let requests = JSONBox(reply["inputRequests"] as? [String: Any] ?? [:])
            let responses = await MCPInputResponder.answers(server: config.name, requests: requests, context: context)
            params = base
            params["inputResponses"] = responses.value
            if let state = reply["requestState"] { params["requestState"] = state }
        }
        guard let result = finished else { throw MCPHTTPError.rpc("The server kept asking for input and never finished the call.") }
        let text = Self.render(result)
        if (result["isError"] as? Bool) == true {
            return "Error: MCP tool '\(name)' on '\(config.name)' reported an error: \(text.isEmpty ? "(no message)" : text)"
        }
        return text.isEmpty ? "(no output)" : text
    }

    /// One request, with a single reconnect if the server has forgotten the session.
    private func request(
        _ method: String, params: [String: Any], timeout: TimeInterval, context: MCPInputContext? = nil
    ) async throws -> [String: Any] {
        do {
            return try await requestOnce(method, params: params, timeout: timeout, context: context)
        } catch MCPHTTPError.sessionExpired {
            try await initialize()
            return try await requestOnce(method, params: params, timeout: timeout, context: context)
        } catch MCPHTTPError.headerMismatch where method == "tools/call" {
            // The tool's header annotations changed under us: re-read the catalog, then try once more.
            _ = try? await listTools()
            return try await requestOnce(method, params: params, timeout: timeout, context: context)
        } catch MCPHTTPError.auth(let had) where !had {
            // A signed-in connector whose token was refused: refresh it once and try again.
            guard await oauth.refresh(config) != nil else { throw MCPHTTPError.auth(hadCredentials: false) }
            return try await requestOnce(method, params: params, timeout: timeout, context: context)
        }
    }

    private func requestOnce(
        _ method: String, params: [String: Any], timeout: TimeInterval, context: MCPInputContext?
    ) async throws -> [String: Any] {
        if !initialized { try await initialize() }
        let id = takeId()
        let message: [String: Any]
        do {
            let body: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": isModern ? MCPModern.withMeta(params) : params]
            if let context, !isModern, method == "tools/call", !MCPInput.currentCapabilities().isEmpty {
                // An older server may ask a question in the middle of the call, on the response stream.
                message = try await streamingCall(id: id, body: body, timeout: timeout, context: context)
            } else {
                let (data, http) = try await post(body, timeout: timeout)
                message = try Self.extractResponse(data: data, contentType: http.value(forHTTPHeaderField: "Content-Type"), id: id)
            }
        } catch {
            // A request we gave up on (timed out, or the turn was cancelled) is cancelled at the server too,
            // so it stops working on it. Best effort: the notification itself may not get through.
            let gaveUp = error is CancellationError || (error as? URLError)?.code == .timedOut || (error as? URLError)?.code == .cancelled
            // Stateless HTTP: giving up closes the response stream, which is the cancellation.
            if gaveUp && !isModern {
                let reason = error is CancellationError || (error as? URLError)?.code == .cancelled ? "cancelled by the user" : "timed out"
                _ = try? await post([
                    "jsonrpc": "2.0", "method": "notifications/cancelled",
                    "params": ["requestId": id, "reason": reason],
                ], timeout: 5)
            }
            throw error
        }
        if let error = message["error"] as? [String: Any] {
            if (error["code"] as? Int) == MCPModern.headerMismatch { throw MCPHTTPError.headerMismatch }
            throw MCPHTTPError.rpc("MCP Error from '\(config.name)': \(error["message"] as? String ?? "\(error)")")
        }
        return message["result"] as? [String: Any] ?? [:]
    }

    /// A legacy `tools/call` whose reply may be an event stream carrying requests from the server
    /// (`elicitation/create`, `sampling/createMessage`, `ping`). Each is answered with a separate POST.
    private func streamingCall(id: Int, body: [String: Any], timeout: TimeInterval, context: MCPInputContext, retriedAuth: Bool = false) async throws -> [String: Any] {
        guard let url = URL(string: config.url), !config.url.isEmpty else { throw MCPHTTPError.badURL(config.url) }
        await refreshAuth()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(timeout, 300)
        applyHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, response) = try await urlSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw MCPHTTPError.malformed("no HTTP response") }
        guard (200...299).contains(http.statusCode) else {
            let challenge = http.value(forHTTPHeaderField: "WWW-Authenticate")
            if http.statusCode == 403, !hadCredentials, MCPOAuth.challengeValue("error", in: challenge) == "insufficient_scope" {
                await oauth.noteRequiredScope(config, MCPOAuth.challengeValue("scope", in: challenge) ?? "")
                throw MCPHTTPError.insufficientScope
            }
            if http.statusCode == 401, !hadCredentials, !retriedAuth, oauthBearer != nil, await oauth.refresh(config) != nil {
                return try await streamingCall(id: id, body: body, timeout: timeout, context: context, retriedAuth: true)
            }
            var data = Data()
            for try await byte in bytes { data.append(byte); if data.count >= 4096 { break } }
            try check(http, data)
            throw MCPHTTPError.http(http.statusCode, "")
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        guard contentType?.lowercased().contains("text/event-stream") == true else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            return try Self.extractResponse(data: data, contentType: contentType, id: id)
        }
        let server = config.name
        var answer: JSONBox?
        try await MCPModern.forEachEvent(in: bytes) { event in
            guard let payload = event.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return false }
            if let method = object["method"] as? String {
                guard let requestId = object["id"] else { return false } // a notification
                if method == "ping" { await self.reply(id: requestId, response: ["result": [String: Any]()]); return false }
                let responses = await MCPInputResponder.answers(server: server, requests: JSONBox(["r": object]), context: context)
                let one = responses.value["r"] as? [String: Any] ?? [:]
                await self.reply(id: requestId, response: one["error"] != nil ? one : ["result": one])
                return false
            }
            guard object["result"] != nil || object["error"] != nil else { return false }
            let matches = (object["id"] as? Int) == id || Int(object["id"] as? String ?? "") == id
            if matches { answer = JSONBox(object); return true }
            return false
        }
        guard let answer else { throw MCPHTTPError.malformed("the event stream had no reply to request \(id)") }
        return answer.value
    }

    private func reply(id: Any, response: [String: Any]) async {
        var message: [String: Any] = ["jsonrpc": "2.0", "id": id]
        for (key, value) in response { message[key] = value }
        _ = try? await post(message, timeout: 15)
    }

    // MARK: - subscriptions/listen

    /// Replaces the old GET stream: one long-lived request naming the notifications we want. When the
    /// tool list changes the caller is told, and the stream is reopened if it drops.
    private func startListening() {
        listenTask?.cancel()
        guard let url = URL(string: config.url) else { return }
        listenTask = Task { [weak self] in
            var delay: UInt64 = 1_000_000_000
            while !Task.isCancelled {
                guard let self else { return }
                let body: [String: Any] = [
                    "jsonrpc": "2.0", "id": await self.takeId(), "method": "subscriptions/listen",
                    "params": MCPModern.withMeta(["notifications": ["toolsListChanged": true]]),
                ]
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = 3600
                await self.refreshAuth()
                await self.applyListenHeaders(&request)
                request.httpBody = try? JSONSerialization.data(withJSONObject: body)
                do {
                    let (bytes, response) = try await self.urlSession.bytes(for: request)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { return }
                    delay = 1_000_000_000
                    try await MCPModern.forEachEvent(in: bytes) { event in
                        if Self.isToolsChanged(event) { await self.notifyToolsChanged() }
                        return false
                    }
                } catch {
                    if Task.isCancelled { return }
                }
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, 30_000_000_000)
            }
        }
    }

    private func applyListenHeaders(_ request: inout URLRequest) {
        modernHeaders = MCPModern.requestHeaders(method: "subscriptions/listen", params: [:])
        applyHeaders(to: &request)
    }

    private func notifyToolsChanged() { onToolsChanged?() }

    nonisolated static func isToolsChanged(_ event: String) -> Bool {
        guard let data = event.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["method"] as? String == "notifications/tools/list_changed"
    }

    private func takeId() -> Int {
        defer { nextId += 1 }
        return nextId
    }

    // MARK: - Transport

    private func applyHeaders(to request: inout URLRequest) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (key, value) in AgentSecrets.expand(config.headers) { request.setValue(value, forHTTPHeaderField: key) }
        // Optional bearer token via env["MCP_TOKEN"] / env["token"] / env["TOKEN"]. The env is
        // *only* read for this: it is a process environment for stdio servers, not a header set.
        if request.value(forHTTPHeaderField: "Authorization") == nil,
           let token = AgentSecrets.expand(config.env)["MCP_TOKEN"] ?? AgentSecrets.expand(config.env)["token"] ?? AgentSecrets.expand(config.env)["TOKEN"], !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if request.value(forHTTPHeaderField: "Authorization") == nil, let oauthBearer {
            request.setValue(oauthBearer, forHTTPHeaderField: "Authorization")
        }
        if isModern {
            // Stateless: no session id; the version, method and mirrored parameters ride in headers.
            for (key, value) in modernHeaders { request.setValue(value, forHTTPHeaderField: key) }
            return
        }
        if initialized { request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let sessionId { request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id") }
    }

    private var modernHeaders: [String: String] = [:]
    /// The bearer token from a sign-in, when the connector has one and no token was pasted.
    private var oauthBearer: String?

    private func refreshAuth() async {
        oauthBearer = hadCredentials ? nil : await oauth.bearer(for: config)
    }
    /// The JSON-RPC error code of the last non-2xx reply, when its body had one.
    private var lastErrorCode: Int?

    private var hadCredentials: Bool {
        config.headers.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
            || config.env["MCP_TOKEN"] != nil || config.env["token"] != nil || config.env["TOKEN"] != nil
    }

    private func post(
        _ body: [String: Any], timeout: TimeInterval, retriedAuth: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: config.url), !config.url.isEmpty else {
            throw MCPHTTPError.badURL(config.url)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        if isModern, let method = body["method"] as? String {
            let params = body["params"] as? [String: Any] ?? [:]
            let schema = (params["name"] as? String).flatMap { toolSchemas[$0] }
            modernHeaders = MCPModern.requestHeaders(method: method, params: params, inputSchema: schema)
        }
        await refreshAuth()
        applyHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MCPHTTPError.malformed("no HTTP response")
        }
        // A signed-in connector whose token the server refused (revoked, or expired early): refresh once and
        // send the same request again. This is here, not in `request`, so the first request of a session
        // (`server/discover`, `initialize`) is covered too.
        if http.statusCode == 403, !hadCredentials, MCPOAuth.challengeValue("error", in: http.value(forHTTPHeaderField: "WWW-Authenticate")) == "insufficient_scope" {
            await oauth.noteRequiredScope(config, MCPOAuth.challengeValue("scope", in: http.value(forHTTPHeaderField: "WWW-Authenticate")) ?? "")
            throw MCPHTTPError.insufficientScope
        }
        if (http.statusCode == 401), !hadCredentials, !retriedAuth, oauthBearer != nil,
           await oauth.refresh(config) != nil {
            return try await post(body, timeout: timeout, retriedAuth: true)
        }
        try check(http, data)
        return (data, http)
    }

    /// Throws for a non-2xx reply.
    private func check(_ http: HTTPURLResponse, _ data: Data) throws {
        switch http.statusCode {
        case 200...299:
            return
        case 401, 403:
            throw MCPHTTPError.auth(hadCredentials: hadCredentials)
        case 404 where sessionId != nil:
            // A session id was issued and is now unknown: the server restarted or expired it.
            throw MCPHTTPError.sessionExpired
        default:
            lastErrorCode = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
                .flatMap { $0["error"] as? [String: Any] }.flatMap { $0["code"] as? Int }
            if lastErrorCode == MCPModern.headerMismatch { throw MCPHTTPError.headerMismatch }
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw MCPHTTPError.http(http.statusCode, snippet)
        }
    }

    // MARK: - Parsing (pure, so it can be tested without a server)

    /// The JSON-RPC message answering `id`, from either a JSON body or an SSE stream of them.
    static func extractResponse(data: Data, contentType: String?, id: Int) throws -> [String: Any] {
        func matches(_ object: [String: Any]) -> Bool {
            guard object["result"] != nil || object["error"] != nil else { return false }
            if let value = object["id"] as? Int { return value == id }
            if let value = object["id"] as? String { return Int(value) == id }
            return false
        }
        func find(in json: Any) -> [String: Any]? {
            if let object = json as? [String: Any], matches(object) { return object }
            if let array = json as? [[String: Any]] { return array.first(where: matches) }
            return nil
        }

        let isStream = contentType?.lowercased().contains("text/event-stream") == true
        if !isStream {
            guard let json = try? JSONSerialization.jsonObject(with: data) else {
                // Some servers label an SSE body `application/json`; try that before giving up.
                if let found = scanEvents(String(decoding: data, as: UTF8.self), where: find) { return found }
                throw MCPHTTPError.malformed("the body was not JSON")
            }
            if let found = find(in: json) { return found }
            throw MCPHTTPError.malformed("no reply to request \(id)")
        }
        if let found = scanEvents(String(decoding: data, as: UTF8.self), where: find) { return found }
        throw MCPHTTPError.malformed("the event stream had no reply to request \(id)")
    }

    private static func scanEvents(_ text: String, where find: (Any) -> [String: Any]?) -> [String: Any]? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for event in normalized.components(separatedBy: "\n\n") {
            var dataLines: [String] = []
            for line in event.components(separatedBy: "\n") where line.hasPrefix("data:") {
                var value = String(line.dropFirst(5))
                if value.hasPrefix(" ") { value.removeFirst() }
                dataLines.append(value)
            }
            guard !dataLines.isEmpty,
                  let payload = dataLines.joined(separator: "\n").data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: payload),
                  let found = find(json) else { continue }
            return found
        }
        return nil
    }

    /// A `tools/call` result as text.
    static func render(_ result: [String: Any]) -> String {
        var parts: [String] = []
        for item in (result["content"] as? [[String: Any]]) ?? [] {
            switch item["type"] as? String {
            case "text":
                if let text = item["text"] as? String { parts.append(text) }
            case "image" where item["data"] is String:
                parts.append(MCPMedia.describeImage(base64: item["data"] as? String ?? "", mimeType: item["mimeType"] as? String ?? "image/png"))
            case "image", "audio":
                let kind = item["type"] as? String ?? "media"
                let mime = item["mimeType"] as? String
                parts.append(mime.map { "[\(kind) \($0)]" } ?? "[\(kind)]")
            case "resource":
                let resource = item["resource"] as? [String: Any]
                if let text = resource?["text"] as? String { parts.append(text) }
                else if let uri = resource?["uri"] as? String { parts.append("[resource \(uri)]") }
            case "resource_link":
                parts.append("[resourceLink \(item["name"] as? String ?? "") \(item["uri"] as? String ?? "")]")
            default:
                break
            }
        }
        if parts.isEmpty, let structured = result["structuredContent"],
           JSONSerialization.isValidJSONObject(structured),
           let data = try? JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return parts.joined(separator: "\n")
    }
}
