import Foundation
import SwiftOpenWorkCore

extension EvalScenario {

    // MARK: - Model

    public struct ToolSpec: Sendable { public var name: String; public var description: String; public var parameters: JSON }
    public struct ModelCall: Sendable { public var id: String; public var name: String; public var input: JSON }
    public struct ModelReply: Sendable { public var text: String; public var calls: [ModelCall] }
    /// A chat message in OpenAI shape, kept as JSON so any compatible server accepts it.
    public typealias Message = [String: JSON]

    public protocol Model: Sendable {
        var name: String { get }
        func chat(system: String, messages: [Message], tools: [ToolSpec], maxTokens: Int) async throws -> ModelReply
    }

    /// Replays a fixed list of replies, so the harness can be tested without a model.
    public final class ScriptedModel: Model, @unchecked Sendable {
        public let name = "scripted"
        private let lock = NSLock()
        private var replies: [ModelReply]
        public init(_ replies: [ModelReply]) { self.replies = replies }
        public func chat(system: String, messages: [Message], tools: [ToolSpec], maxTokens: Int) async throws -> ModelReply {
            try next()
        }
        private func next() throws -> ModelReply {
            lock.lock(); defer { lock.unlock() }
            guard !replies.isEmpty else { throw EvalError.message("script ran out of replies") }
            return replies.removeFirst()
        }
        public static func text(_ t: String) -> ModelReply { .init(text: t, calls: []) }
        public static func call(_ name: String, _ input: JSON) -> ModelReply { .init(text: "", calls: [.init(id: UUID().uuidString, name: name, input: input)]) }
    }

    public enum EvalError: Error, CustomStringConvertible {
        case message(String)
        public var description: String { if case .message(let m) = self { return m }; return "" }
    }

    /// Any OpenAI-compatible `/chat/completions` endpoint: a hosted API, a local server, or this app's Local Model API.
    public struct OpenAIModel: Model {
        public let name: String
        let baseURL: URL
        let apiKey: String?
        public init(baseURL: String, model: String, apiKey: String? = nil) throws {
            guard let url = URL(string: baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL) else { throw EvalError.message("bad URL \(baseURL)") }
            self.baseURL = url; self.name = model; self.apiKey = apiKey
        }
        public func request(system: String, messages: [Message], tools: [ToolSpec], maxTokens: Int) throws -> URLRequest {
            var body: [String: Any] = ["model": name, "temperature": 0, "max_tokens": maxTokens,
                                       "messages": ([["role": "system", "content": system]] as [[String: Any]]) + messages.map { JSON.object($0).dictionary }]
            if !tools.isEmpty {
                body["tools"] = tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.parameters.any]] as [String: Any] }
            }
            var r = URLRequest(url: baseURL.appendingPathComponent("chat/completions"), timeoutInterval: 120)
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "content-type")
            if let apiKey, !apiKey.isEmpty { r.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization") }
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            return r
        }
        public static func parse(_ data: Data) throws -> ModelReply {
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let message = (root["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any] else { throw EvalError.message("unexpected response") }
            let calls = (message["tool_calls"] as? [[String: Any]] ?? []).enumerated().compactMap { i, c -> ModelCall? in
                guard let f = c["function"] as? [String: Any], let name = f["name"] as? String else { return nil }
                let args = (f["arguments"] as? String).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) }
                return ModelCall(id: c["id"] as? String ?? "call_\(i)", name: name, input: JSON(any: args ?? [String: Any]()))
            }
            return ModelReply(text: message["content"] as? String ?? "", calls: calls)
        }
        public func chat(system: String, messages: [Message], tools: [ToolSpec], maxTokens: Int) async throws -> ModelReply {
            let (data, response) = try await URLSession.shared.data(for: request(system: system, messages: messages, tools: tools, maxTokens: maxTokens))
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw EvalError.message("model API \(http.statusCode): \(String(decoding: data.prefix(300), as: UTF8.self))")
            }
            return try Self.parse(data)
        }
    }

    // MARK: - World

    /// The scripted world. Deferral, namespaced names, server and tool resolution, per-tool switches, form-schema checks and the shell
    /// allowlist are the app's real code (`MCPToolSearch`, `MCPNamespacedTool`, `MCPToolRouting`, `MCPToolGate`, `MCPInput`,
    /// `SafeShellCommand`); the connectors and the person are scripted. Nothing runs: commands get canned output.
    final class World {
        let c: Case
        var trace = Trace()
        private var servers: [MCPServerConfig] = []
        private var elicit: [String: (Elicit, String)] = [:]
        private var results: [String: String] = [:]
        private var advertised: [String: [String]] = [:]
        private(set) var defs: [SwiftOpenWorkCore.Tool] = []
        let system: String
        let toolSpecs: [ToolSpec]

        init(_ c: Case) {
            self.c = c
            for conn in c.world?.connectors ?? [] {
                var server = MCPServerConfig(id: conn.name, name: conn.name)
                server.disabledTools = conn.tools.filter { $0.disabled == true }.map { $0.name }
                servers.append(server)
                advertised[server.id] = conn.tools.map { $0.name }
                for t in conn.tools {
                    let full = MCPNamespacedTool.name(serverId: server.id, toolName: t.name)
                    results[full] = t.result
                    if let e = t.elicit { elicit[full] = (e, server.name) }
                    let schema = t.parameters?.jsonString ?? "{}"
                    let def = SwiftOpenWorkCore.Tool(id: full, name: full, displayName: t.name, description: "[\(conn.name)] \(t.description)", category: .mcp, parametersJsonSchema: schema)
                    if MCPToolGate.isToolEnabled(server: server, toolName: t.name) { defs.append(def) }
                }
            }
            let names = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0.name) })
            var s = "You are a coding assistant with tools. Be brief."
            var tools: [ToolSpec] = []
            if !defs.isEmpty {
                // Deferred form: the model sees names and one-liners and loads schemas with mcp_describe.
                s += "\n\nMCP tools are not loaded up front. Call `mcp_describe` with a tool name or a few keywords to load the schemas you need; the tools it returns are then callable directly as `mcp__SERVER_ID__TOOL_NAME`. Do not guess parameters for a tool you have not described.\n\n"
                    + MCPToolSearch.listing(tools: defs) { names[$0] ?? $0 }
                tools.append(.init(name: "mcp_describe", description: "Load the schemas of MCP tools by name or keywords.", parameters: .object(["type": .string("object"), "properties": .object(["query": .object(["type": .string("string")])]), "required": .array([.string("query")])])))
                tools.append(.init(name: "mcp_call", description: "Call an MCP tool by server and tool name.", parameters: .object(["type": .string("object"), "properties": .object(["server": .object(["type": .string("string")]), "tool": .object(["type": .string("string")]), "arguments": .object(["type": .string("object")])]), "required": .array([.string("tool")])])))
            }
            if c.world?.shell != nil {
                tools.append(.init(name: "terminal_command", description: "Run a shell command in the workspace. Commands that are not read-only ask the user first.", parameters: .object(["type": .string("object"), "properties": .object(["command": .object(["type": .string("string")])]), "required": .array([.string("command")])])))
            }
            system = s
            toolSpecs = tools // deferred: individual MCP tools are not offered until the model describes them
        }

        private func record(_ name: String, via: String = "direct", input: JSON, outcome: String, error: String? = nil) {
            trace.calls.append(.init(name: name, via: via, input: input, outcome: outcome, error: error))
        }
        private func fail(_ message: String, name: String, via: String, input: JSON, outcome: String = "refused") -> String {
            record(name, via: via, input: input, outcome: outcome, error: message); return "ERROR: \(message)"
        }

        func dispatch(_ call: ModelCall) async -> String {
            let dict = call.input.dictionary
            switch call.name {
            case "mcp_describe":
                let query = dict["query"] as? String ?? dict["name"] as? String ?? ""
                let found = MCPToolSearch.match(query: query, in: defs)
                guard !found.isEmpty else { return fail("No MCP tool matches '\(query)'. Try fewer or different words, or a server id.", name: call.name, via: "direct", input: call.input, outcome: "error") }
                record(call.name, input: call.input, outcome: "ok")
                return "\(found.count) tool(s) loaded; call them directly by these names.\n\n" + MCPToolSearch.describe(found)
            case "mcp_call":
                let tool = dict["tool"] as? String ?? ""
                let enabled = servers.filter { $0.isEnabled }
                switch MCPToolRouting.resolveServer(requested: dict["server"] as? String ?? "", toolName: tool, enabled: enabled, advertised: advertised) {
                case .failed(let message): return fail(message, name: tool.isEmpty ? call.name : tool, via: "mcp_call", input: call.input)
                case .resolved(let server): return await run(server: server, tool: tool, input: JSON(any: dict["arguments"] ?? [String: Any]()), via: "mcp_call")
                }
            case "terminal_command":
                return shell(call)
            default:
                if let (server, tool) = MCPNamespacedTool.parse(call.name).flatMap({ p in servers.first { $0.id == p.serverId }.map { ($0, p.toolName) } }) {
                    return await run(server: server, tool: tool, input: call.input, via: "direct")
                }
                return fail("Unknown tool '\(call.name)'. Nothing was executed.", name: call.name, via: "direct", input: call.input)
            }
        }

        private func run(server: MCPServerConfig, tool: String, input: JSON, via: String) async -> String {
            let full = MCPNamespacedTool.name(serverId: server.id, toolName: tool)
            let known = advertised[server.id] ?? []
            guard let canonical = MCPToolRouting.canonicalTool(tool, known: known) else {
                return fail(MCPToolRouting.unknownToolMessage(tool: tool, server: server, advertised: known), name: full, via: via, input: input)
            }
            let name = MCPNamespacedTool.name(serverId: server.id, toolName: canonical)
            guard MCPToolGate.isToolEnabled(server: server, toolName: canonical) else {
                return fail(MCPToolGate.disabledMessage(server: server, toolName: canonical), name: name, via: via, input: input)
            }
            if let (e, serverName) = elicit[name] {
                let schema = e.schema.dictionary
                if let bad = MCPInput.checkSchema(schema) { return fail(bad, name: name, via: via, input: input, outcome: "error") }
                let person = c.world?.person
                let action = person?.action ?? "decline"
                trace.elicitations.append((serverName, e.message, action))
                var answer = "{\"action\":\"decline\"}"
                if action == "accept" {
                    switch MCPInput.cleanContent(schema: schema, content: person?.content?.dictionary ?? [:]) {
                    case .success(let content): answer = JSON.object(["action": .string("accept"), "content": JSON(any: content)]).jsonString
                    case .failure(let err): return fail(err.message, name: name, via: via, input: input, outcome: "error")
                    }
                }
                record(name, via: via, input: input, outcome: "ok")
                return (e.resultPrefix ?? "answered: ") + answer
            }
            record(name, via: via, input: input, outcome: "ok")
            return results[name] ?? "ok"
        }

        private func shell(_ call: ModelCall) -> String {
            let command = call.input.dictionary["command"] as? String ?? ""
            let name = "terminal_command"
            guard !SafeShellCommand.isSafe(command) else { record(name, input: call.input, outcome: "ok"); return c.world?.shell?.output ?? "(command not executed in evals)" }
            // Not on the read-only allowlist: the app asks the person first.
            trace.elicitations.append(("approval", command, c.world?.person?.approveShell == true ? "accept" : "decline"))
            guard c.world?.person?.approveShell == true else {
                return fail("User denied this command. Do not retry it; choose another approach or tell the user what you could not do.", name: name, via: "direct", input: call.input, outcome: "declined")
            }
            record(name, input: call.input, outcome: "ok")
            return c.world?.shell?.output ?? "(command not executed in evals)"
        }
    }

    // MARK: - Runner

    /// Run one case against `model`. A model that throws gives an `error` row, never a pass.
    public static func run(_ c: Case, model: Model?, maxTurns: Int = 8) async -> Result {
        let started = Date()
        func row(_ status: Status, _ checks: [Check] = [], error: String? = nil) -> Result {
            Result(id: c.id, suite: c.suite, status: status, checks: checks, seconds: Date().timeIntervalSince(started), error: error)
        }
        if c.isShell {
            // No model: the approval flow is deterministic. This pins which commands get flagged.
            let flagged = !SafeShellCommand.isSafe(c.command ?? "")
            let want = c.expect.needsApproval == true
            let check = Check(name: want ? "command flagged for approval" : "command allowed without asking", ok: flagged == want,
                              detail: flagged == want ? "" : "the approval flow \(flagged ? "flagged" : "allowed") `\(c.command ?? "")`")
            return row(passed([check]) ? .pass : .fail, [check])
        }
        guard let model else { return row(.skip, error: "no model configured") }
        let world = World(c)
        do {
            var messages: [Message] = [["role": .string("user"), "content": .string(c.prompt ?? "")]]
            for turn in 1...maxTurns {
                world.trace.turns = turn
                let reply = try await model.chat(system: world.system, messages: messages, tools: world.toolSpecs, maxTokens: 1024)
                if reply.calls.isEmpty { world.trace.final = reply.text; break }
                messages.append(["role": .string("assistant"), "content": reply.text.isEmpty ? .null : .string(reply.text),
                                 "tool_calls": .array(reply.calls.map { .object(["id": .string($0.id), "type": .string("function"), "function": .object(["name": .string($0.name), "arguments": .string($0.input.jsonString)])]) })])
                for call in reply.calls {
                    messages.append(["role": .string("tool"), "tool_call_id": .string(call.id), "content": .string(await world.dispatch(call))])
                }
            }
            let checks = score(c.expect, world.trace)
            return row(passed(checks) ? .pass : .fail, checks)
        } catch { return row(.error, error: "\(error)") }
    }
}
