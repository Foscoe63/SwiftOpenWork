import Foundation
import SwiftOpenWorkCore

/// What `MCPClientManager` needs from a stdio server session, so the stateless session and the
/// official-SDK (handshake) session are interchangeable.
public protocol MCPStdioSession: Actor {
    var serverInstructions: String? { get }
    var isRunning: Bool { get }
    func setToolsChanged(_ handler: @escaping @Sendable () -> Void)
    func start() async throws -> [MCPToolDefinition]
    func refreshTools() async throws -> [MCPToolDefinition]
    func resourceAction(_ action: String, target: String, arguments: [String: String]) async throws -> String
    func callTool(name: String, arguments: sending [String: Any]) async throws -> String
    func stop() async
}

extension MCPSDKSession: MCPStdioSession {}

/// A stdio server spoken to with the stateless protocol (revision 2026-07-28): no `initialize`,
/// `server/discover` to confirm the era, `_meta` on every request, `subscriptions/listen` for
/// change notifications. `start()` throws `MCPModern.LegacyServer` when the server is older, after
/// stopping the process, so the caller can start it again with the handshake session.
public actor MCPModernStdioSession: MCPStdioSession {
    public let config: MCPServerConfig
    public private(set) var serverInstructions: String?

    private var process: Process?
    private var inPipe: Pipe?
    private var writer: FileHandle?
    private var pending: [Int: CheckedContinuation<JSONBox, Error>] = [:]
    private var nextId = 1
    private var readTask: Task<Void, Never>?
    private var onToolsChanged: (@Sendable () -> Void)?
    private var toolsChangedWanted = true

    public init(config: MCPServerConfig) { self.config = config }

    public func setToolsChanged(_ handler: @escaping @Sendable () -> Void) { onToolsChanged = handler }

    public var isRunning: Bool { process?.isRunning == true }

    // MARK: - Lifecycle

    public func start() async throws -> [MCPToolDefinition] {
        await stop()
        let process = Process()
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardError = errPipe

        let env = ToolExecutionEngine.defaultEnvironment(custom: AgentSecrets.expand(config.env))
        let launchArgs = MCPClientManager.sanitizedStdioArgs(command: config.command, name: config.name, args: config.args)
        let resolved = MCPSDKSession.preferProjectInterpreter(
            MCPClientManager.resolveExecutable(config.command, environment: env),
            command: config.command, args: launchArgs
        )
        if resolved.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: resolved)
            process.arguments = launchArgs
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [config.command] + launchArgs
        }
        if !config.workingDirectory.isEmpty {
            process.currentDirectoryURL = URL(fileURLWithPath: config.workingDirectory)
        }
        process.environment = env
        process.standardInput = inPipe
        process.standardOutput = outPipe
        try process.run()
        MCPProcessRegistry.register(process.processIdentifier)
        errPipe.fileHandleForReading.readabilityHandler = { _ = $0.availableData }

        self.process = process
        self.inPipe = inPipe
        self.writer = inPipe.fileHandleForWriting

        // Lines are decoded in arrival order through one stream, never one Task per chunk.
        let (stream, feed) = AsyncStream<Data>.makeStream()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; feed.finish() } else { feed.yield(data) }
        }
        readTask = Task { [weak self] in
            var buffer = Data()
            for await chunk in stream {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    await self?.handle(line: Data(line))
                }
            }
            await self?.failAll(MCPSDKError.processExited("MCP '\(self?.config.name ?? "server")' closed its output."))
        }

        // Era probe. Anything but a modern answer (an error, silence, garbage) means an older server.
        do {
            let result = try await send("server/discover", params: [:], timeout: 6)
            guard let found = MCPModern.parseDiscover(result) else { throw MCPModern.LegacyServer() }
            serverInstructions = found.instructions
        } catch {
            await stop()
            throw MCPModern.LegacyServer()
        }

        let tools = try await listTools()
        openListen()
        return tools
    }

    public func stop() async {
        readTask?.cancel()
        readTask = nil
        failAll(MCPSDKError.notConnected)
        let pid = process?.processIdentifier
        let descendants = pid.map { ProcessTree.liveDescendants(of: $0) } ?? []
        try? writer?.close()
        if let process {
            if process.isRunning {
                ProcessTree.terminate(process.processIdentifier, alsoStopping: descendants)
            } else {
                for child in descendants where kill(child, 0) == 0 { kill(child, SIGTERM) }
            }
            MCPProcessRegistry.unregister(process.processIdentifier)
        }
        process = nil
        inPipe = nil
        writer = nil
    }

    // MARK: - Messages

    private func write(_ message: [String: Any]) {
        guard let writer, var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        try? writer.write(contentsOf: data)
    }

    private func handle(line: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let id = message["id"] as? Int, message["method"] == nil, let continuation = pending.removeValue(forKey: id) {
            if let error = message["error"] as? [String: Any] {
                let code = error["code"] as? Int ?? 0
                let text = error["message"] as? String ?? "\(error)"
                continuation.resume(throwing: MCPSDKError.toolError("MCP error \(code): \(text)"))
            } else {
                continuation.resume(returning: JSONBox(message["result"] as? [String: Any] ?? [:]))
            }
            return
        }
        // Servers must not send requests under this protocol; anything with a method and an id is ignored.
        if message["id"] == nil, message["method"] as? String == "notifications/tools/list_changed" {
            onToolsChanged?()
        }
    }

    private func failAll(_ error: Error) {
        let waiting = pending
        pending = [:]
        for (_, continuation) in waiting { continuation.resume(throwing: error) }
    }

    private func openListen() {
        guard toolsChangedWanted else { return }
        let id = nextId
        nextId += 1
        write([
            "jsonrpc": "2.0", "id": id, "method": "subscriptions/listen",
            "params": MCPModern.withMeta(["notifications": ["toolsListChanged": true]]),
        ])
    }

    private func send(_ method: String, params: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        let id = nextId
        nextId += 1
        let body: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": MCPModern.withMeta(params)]
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.expire(id, after: timeout)
        }
        defer { timer.cancel() }
        let box: JSONBox = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                write(body)
            }
        } onCancel: {
            Task { await self.cancel(id, reason: "cancelled by the user") }
        }
        return box.value
    }

    private func expire(_ id: Int, after seconds: TimeInterval) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        write(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": id, "reason": "timed out"]])
        continuation.resume(throwing: MCPSDKError.timedOut("request", Int(seconds)))
    }

    private func cancel(_ id: Int, reason: String) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        // Over stdio the cancellation is a notification (over HTTP it is closing the response).
        write(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": id, "reason": reason]])
        continuation.resume(throwing: CancellationError())
    }

    // MARK: - API

    private func listTools() async throws -> [MCPToolDefinition] {
        var tools: [MCPToolDefinition] = []
        var cursor: String?
        var pages = 0
        repeat {
            let result = try await send("tools/list", params: cursor.map { ["cursor": $0] } ?? [:], timeout: 20)
            for entry in (result["tools"] as? [[String: Any]]) ?? [] {
                tools.append(MCPToolDefinition.fromToolsListEntry(entry))
            }
            cursor = (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            pages += 1
        } while cursor != nil && pages < 20
        return tools
    }

    public func refreshTools() async throws -> [MCPToolDefinition] { try await listTools() }

    public func callTool(name: String, arguments: sending [String: Any]) async throws -> String {
        guard isRunning else { throw MCPSDKError.notConnected }
        let base: [String: Any] = ["name": name, "arguments": arguments]
        let context = MCPInputContext()
        var params = base
        var finished: [String: Any]?
        for _ in 0..<8 {
            let result = try await send("tools/call", params: params, timeout: MCPSDKSession.callTimeoutSeconds)
            guard (result["resultType"] as? String) == "input_required" else { finished = result; break }
            // The server needs the person or the model: answer, then retry with the answers and its state.
            let requests = JSONBox(result["inputRequests"] as? [String: Any] ?? [:])
            let responses = await MCPInputResponder.answers(server: config.name, requests: requests, context: context)
            params = base
            params["inputResponses"] = responses.value
            if let state = result["requestState"] { params["requestState"] = state }
        }
        guard let result = finished else {
            throw MCPSDKError.toolError("The server kept asking for input and never finished the call.")
        }
        let text = MCPHTTPSession.render(result)
        if (result["isError"] as? Bool) == true {
            throw MCPSDKError.toolError(text.isEmpty ? "Tool returned isError" : text)
        }
        return text.isEmpty ? "(no output)" : text
    }

    public func resourceAction(_ action: String, target: String, arguments: [String: String]) async throws -> String {
        switch action {
        case "list_resources":
            let result = try await send("resources/list", params: [:], timeout: 20)
            let lines = ((result["resources"] as? [[String: Any]]) ?? []).map {
                "- \($0["uri"] as? String ?? "") — \($0["name"] as? String ?? "")"
                    + (($0["description"] as? String).map { ": \($0)" } ?? "")
            }
            return lines.isEmpty ? "(no resources)" : lines.joined(separator: "\n")
        case "read_resource":
            let result = try await send("resources/read", params: ["uri": target], timeout: 30)
            let text = ((result["contents"] as? [[String: Any]]) ?? []).map {
                ($0["text"] as? String) ?? "[\($0["mimeType"] as? String ?? "binary") content]"
            }.joined(separator: "\n")
            return text.isEmpty ? "(empty)" : text
        case "list_prompts":
            let result = try await send("prompts/list", params: [:], timeout: 20)
            let lines = ((result["prompts"] as? [[String: Any]]) ?? []).map { prompt -> String in
                let args = ((prompt["arguments"] as? [[String: Any]]) ?? []).map {
                    (($0["required"] as? Bool) == true ? "" : "?") + ($0["name"] as? String ?? "")
                }.joined(separator: ", ")
                return "- \(prompt["name"] as? String ?? "")" + (args.isEmpty ? "" : "(\(args))")
                    + ((prompt["description"] as? String).map { ": \($0)" } ?? "")
            }
            return lines.isEmpty ? "(no prompts)" : lines.joined(separator: "\n")
        case "get_prompt":
            var params: [String: Any] = ["name": target]
            if !arguments.isEmpty { params["arguments"] = arguments }
            let result = try await send("prompts/get", params: params, timeout: 30)
            return ((result["messages"] as? [[String: Any]]) ?? []).map { message in
                let content = message["content"] as? [String: Any]
                let body = (content?["text"] as? String) ?? "[non-text content]"
                return "\(message["role"] as? String ?? "user"): \(body)"
            }.joined(separator: "\n")
        default:
            return "Unknown action '\(action)'. Use list_resources, read_resource, list_prompts or get_prompt."
        }
    }
}

/// A parsed JSON object handed across the continuation; it is read once and never shared.
public struct JSONBox: @unchecked Sendable {
    public let value: [String: Any]
    public init(_ value: [String: Any]) { self.value = value }
}
