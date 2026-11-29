import Foundation
import SwiftOpenWorkCore

public struct MCPInputError: Error, LocalizedError {
    public let code: Int
    public let message: String
    public var errorDescription: String? { message }
}

/// Elicitation (a server asks the person a question) and sampling (a server asks the app's model
/// to write something) in the middle of a tool call. Under the stateless protocol they arrive as
/// `inputRequests` in an `input_required` result and are answered by retrying the call; on older
/// stdio servers they arrive as requests on the connection. Both end up in `MCPInputResponder`.
public enum MCPInput {
    public static let maxSamples = 5
    public static let maxTokens = 4000

    private static let lock = NSLock()
    nonisolated(unsafe) private static var enabled = false

    /// Called once the app can show the prompts. Until then no capability is declared, so a
    /// conforming server never asks (tests, and headless runs, are in that state).
    public static func setEnabled(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        enabled = value
    }

    public static func currentCapabilities() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return enabled ? ["sampling": [String: Any](), "elicitation": ["form": [String: Any]()]] : [:]
    }

    /// A form schema is a flat object of primitives; anything richer is refused, not guessed at.
    public static func checkSchema(_ schema: [String: Any]?) -> String? {
        guard let schema, schema["type"] as? String == "object",
              let properties = schema["properties"] as? [String: Any] else {
            return "requestedSchema must be an object with properties"
        }
        for (key, raw) in properties {
            guard let property = raw as? [String: Any] else { return "property \(key) is not a schema" }
            guard let type = property["type"] as? String, ["string", "number", "integer", "boolean"].contains(type) else {
                return "property \(key) must be a string, number, integer or boolean"
            }
        }
        return nil
    }

    public struct Field: Identifiable, Equatable {
        public var id: String { key }
        public let key: String
        public let title: String
        public let detail: String?
        public let type: String
        public let options: [String]
        public let required: Bool
        public let defaultValue: String?
    }

    /// A schema default as text. A JSON `true` is an NSNumber that would print as "1".
    static func defaultText(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
        return "\(value)"
    }

    public static func fields(from schema: [String: Any]) -> [Field] {
        let required = Set(schema["required"] as? [String] ?? [])
        let properties = schema["properties"] as? [String: Any] ?? [:]
        return properties.keys.sorted().compactMap { key in
            guard let property = properties[key] as? [String: Any] else { return nil }
            let options = (property["enum"] as? [String])
                ?? (property["oneOf"] as? [[String: Any]])?.compactMap { $0["const"] as? String } ?? []
            return Field(
                key: key, title: property["title"] as? String ?? key,
                detail: property["description"] as? String, type: property["type"] as? String ?? "string",
                options: options, required: required.contains(key),
                defaultValue: Self.defaultText(property["default"])
            )
        }
    }

    /// What the person entered, checked against the schema.
    public static func cleanContent(schema: [String: Any], content: [String: Any]) -> Result<[String: Any], MCPInputError> {
        func bad(_ message: String) -> Result<[String: Any], MCPInputError> { .failure(.init(code: -32602, message: message)) }
        let required = Set(schema["required"] as? [String] ?? [])
        let properties = schema["properties"] as? [String: Any] ?? [:]
        var out: [String: Any] = [:]
        for (key, raw) in properties {
            let property = raw as? [String: Any] ?? [:]
            let type = property["type"] as? String ?? "string"
            let value = content[key]
            if value == nil || value is NSNull || (value as? String) == "" {
                if required.contains(key) { return bad("\(key) is required") }
                continue
            }
            switch type {
            case "boolean":
                if let flag = value as? Bool { out[key] = flag }
                else if let text = value as? String, text == "true" || text == "false" { out[key] = text == "true" }
                else { return bad("\(key) must be true or false") }
            case "number", "integer":
                let number: Double? = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
                guard let number, number.isFinite else { return bad("\(key) must be a number") }
                if type == "integer", number != number.rounded() { return bad("\(key) must be a whole number") }
                if let min = (property["minimum"] as? NSNumber)?.doubleValue, number < min { return bad("\(key) must be at least \(min)") }
                if let max = (property["maximum"] as? NSNumber)?.doubleValue, number > max { return bad("\(key) must be at most \(max)") }
                if type == "integer" {
                    guard let whole = Int(exactly: number) else { return bad("\(key) is out of range") }
                    out[key] = whole
                } else {
                    out[key] = number
                }
            default:
                let text = "\(value!)"
                let options = (property["enum"] as? [String]) ?? (property["oneOf"] as? [[String: Any]])?.compactMap { $0["const"] as? String } ?? []
                if !options.isEmpty, !options.contains(text) { return bad("\(key) must be one of \(options.joined(separator: ", "))") }
                if let min = property["minLength"] as? Int, text.count < min { return bad("\(key) is too short") }
                if let max = property["maxLength"] as? Int, text.count > max { return bad("\(key) is too long") }
                out[key] = text
            }
        }
        return .success(out)
    }

    public struct SamplingRequest: Sendable {
        public let system: String
        public let messages: [(role: String, text: String)]
        public let maxTokens: Int
    }

    /// Text only: other content kinds are noted as omitted rather than sent.
    public static func parseSampling(_ params: [String: Any]) -> SamplingRequest? {
        var messages: [(role: String, text: String)] = []
        for raw in params["messages"] as? [[String: Any]] ?? [] {
            let role = (raw["role"] as? String) == "assistant" ? "assistant" : "user"
            let blocks: [[String: Any]] = (raw["content"] as? [[String: Any]]) ?? (raw["content"] as? [String: Any]).map { [$0] } ?? []
            let text = blocks.map { ($0["type"] as? String) == "text" ? ($0["text"] as? String ?? "") : "[\($0["type"] as? String ?? "content") omitted]" }
                .joined(separator: "\n")
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { messages.append((role, text)) }
        }
        guard !messages.isEmpty else { return nil }
        let requested = (params["maxTokens"] as? NSNumber)?.intValue ?? 1000
        return SamplingRequest(
            system: String((params["systemPrompt"] as? String ?? "").prefix(8000)),
            messages: messages, maxTokens: max(1, min(requested, maxTokens))
        )
    }
}

/// One tool call's view of who to ask and how many samples it has used.
public final class MCPInputContext: @unchecked Sendable {
    private let lock = NSLock()
    private var used = 0
    /// The chat this call belongs to, so its cards show there and nowhere else.
    public let sessionId: String?
    public init(sessionId: String? = AgentRunContext.current?.sessionId) { self.sessionId = sessionId }
    func takeSample() -> Bool {
        lock.lock(); defer { lock.unlock() }
        used += 1
        return used <= MCPInput.maxSamples
    }
}

public enum MCPInputResponder {
    /// The `inputResponses` for one `input_required` result: each request answered, or reported as an error.
    public static func answers(server: String, requests: JSONBox, context: MCPInputContext) async -> JSONBox {
        var responses: [String: Any] = [:]
        for (key, raw) in requests.value {
            let request = raw as? [String: Any] ?? [:]
            do {
                responses[key] = try await respond(
                    server: server, method: request["method"] as? String ?? "",
                    params: request["params"] as? [String: Any] ?? [:], context: context
                )
            } catch let error as MCPInputError {
                responses[key] = ["error": ["code": error.code, "message": error.message]]
            } catch {
                responses[key] = ["error": ["code": -32603, "message": error.localizedDescription]]
            }
        }
        return JSONBox(responses)
    }

    /// The answer to one request from `server`. Throws `MCPInputError` for a refusal or a bad request.
    public static func respond(
        server: String, method: String, params: [String: Any], context: MCPInputContext
    ) async throws -> [String: Any] {
        switch method {
        case "elicitation/create":
            if let mode = params["mode"] as? String, mode != "form" { return ["action": "decline"] } // URL mode is not supported
            let schema = params["requestedSchema"] as? [String: Any]
            if let problem = MCPInput.checkSchema(schema) { throw MCPInputError(code: -32602, message: problem) }
            let message = String((params["message"] as? String ?? "").prefix(2000))
            let answer = await MCPInputBroker.shared.elicit(server: server, message: message, schema: JSONBox(schema!), sessionId: context.sessionId)
            guard answer.action == "accept" else { return ["action": answer.action] }
            switch MCPInput.cleanContent(schema: schema!, content: answer.content.value) {
            case .success(let content): return ["action": "accept", "content": content]
            case .failure(let error): throw error
            }
        case "sampling/createMessage":
            guard let request = MCPInput.parseSampling(params) else { throw MCPInputError(code: -32602, message: "messages is empty") }
            guard context.takeSample() else {
                throw MCPInputError(code: -32602, message: "Too many sampling requests in one call (limit \(MCPInput.maxSamples))")
            }
            guard await MCPInputBroker.shared.confirmSample(server: server, request: request, sessionId: context.sessionId) else {
                throw MCPInputError(code: -1, message: "The user declined this request")
            }
            let done = try await MCPInputBroker.shared.complete(request)
            return [
                "role": "assistant", "content": ["type": "text", "text": done.text],
                "model": done.model, "stopReason": done.stopReason,
            ]
        default:
            throw MCPInputError(code: -32601, message: "\(method) is not supported by this client")
        }
    }
}

/// What a connector is waiting on the person for. The chat shows these as cards.
public struct MCPInputRequest: Identifiable {
    public enum Kind {
        case elicit(message: String, fields: [MCPInput.Field])
        case sample(system: String, messages: [String], maxTokens: Int)
    }
    public let id: String
    public let server: String
    public let kind: Kind
    public let sessionId: String?
}

@MainActor
public final class MCPInputBroker: ObservableObject {
    public static let shared = MCPInputBroker()
    @Published public private(set) var pending: [MCPInputRequest] = []
    private var elicitations: [String: CheckedContinuation<ElicitAnswer, Never>] = [:]
    private var samples: [String: CheckedContinuation<Bool, Never>] = [:]

    private init() {}

    /// A run nobody is watching cannot be asked; the request is declined at once.
    private var unattended: Bool { ToolApprovalManager.shared.isUnattended }

    public func elicit(server: String, message: String, schema: JSONBox, sessionId: String? = nil) async -> ElicitAnswer {
        if unattended { return ElicitAnswer(action: "decline") }
        let id = UUID().uuidString
        let request = MCPInputRequest(id: id, server: server, kind: .elicit(message: message, fields: MCPInput.fields(from: schema.value)), sessionId: sessionId)
        // If the call is cancelled while the card is up, the card goes away and the call is released.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: ElicitAnswer(action: "cancel")); return }
                pending.append(request)
                elicitations[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in self.resolveElicitation(id: id, action: "cancel") }
        }
    }

    public func confirmSample(server: String, request: MCPInput.SamplingRequest, sessionId: String? = nil) async -> Bool {
        if unattended { return false }
        let id = UUID().uuidString
        let card = MCPInputRequest(id: id, server: server, kind: .sample(
            system: request.system, messages: request.messages.map { "\($0.role): \(String($0.text.prefix(4000)))" },
            maxTokens: request.maxTokens
        ), sessionId: sessionId)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: false); return }
                pending.append(card)
                samples[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in self.resolveSample(id: id, allowed: false) }
        }
    }

    public func resolveElicitation(id: String, action: String, content: [String: Any] = [:]) {
        pending.removeAll { $0.id == id }
        elicitations.removeValue(forKey: id)?.resume(returning: ElicitAnswer(action: action, content: JSONBox(content)))
    }

    public func resolveSample(id: String, allowed: Bool) {
        pending.removeAll { $0.id == id }
        samples.removeValue(forKey: id)?.resume(returning: allowed)
    }

    /// For when a run is stopped: cards of that chat (or every card, when no chat is named) are cleared and their calls released.
    public func cancelAll(sessionId: String? = nil) {
        let doomed = pending.filter { sessionId == nil || $0.sessionId == nil || $0.sessionId == sessionId }.map(\.id)
        for id in doomed {
            if elicitations[id] != nil { resolveElicitation(id: id, action: "cancel") }
            else { resolveSample(id: id, allowed: false) }
        }
    }

    /// Runs the request on the model the user has selected, with no tools.
    public func complete(_ request: MCPInput.SamplingRequest) async throws -> (text: String, model: String, stopReason: String) {
        guard let host = EngineHosting.host else { throw MCPInputError(code: -32603, message: "No model is available") }
        let provider = host.currentProvider, model = host.currentModel
        let collector = TextCollector()
        let messages = request.messages.map { ChatMessage(role: $0.role == "assistant" ? .assistant : .user, content: $0.text) }
        try await ProviderRouter.shared.stream(
            provider: provider, model: model, systemPrompt: request.system, messages: messages,
            temperature: 0.7, maxTokens: request.maxTokens, reasoningEffort: .off,
            onChunk: { collector.add($0) }
        )
        let (text, finish) = collector.result
        return (text, model.id, finish == "length" || finish == "max_tokens" ? "maxTokens" : "endTurn")
    }
}

private final class TextCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private var finish: String?
    func add(_ chunk: LLMStreamChunk) {
        lock.lock(); defer { lock.unlock() }
        text += chunk.deltaText
        if let reason = chunk.finishReason { finish = reason }
    }
    var result: (String, String?) { lock.lock(); defer { lock.unlock() }; return (text, finish) }
}

public struct ElicitAnswer: Sendable {
    public let action: String
    public let content: JSONBox
    public init(action: String, content: JSONBox = JSONBox([:])) { self.action = action; self.content = content }
}
