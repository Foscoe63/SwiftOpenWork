import Foundation
import SwiftOpenWorkCore

/// The tools exposed to the model in one request, and the check that a call stays inside them.
///
/// The dispatcher resolves aliases and runs any name it is given, so a guessed name, or a tool
/// that was on offer in an earlier turn but not this one, used to run if a handler existed. The
/// scope is built from the exact list sent with the request (`availableTools`) and carried in
/// `AgentRunContext.Frame`; `ToolExecutionEngine.execute` refuses anything outside it before any
/// rule, hook or handler sees the call. No scope (tests, Shortcuts, mocks) means no restriction.
public struct ToolExecutionScope: Sendable {
    /// Canonical name -> JSON schema string, for every tool in the request.
    public let schemas: [String: String]

    /// Tools that stay callable whatever the list says: the discovery and bookkeeping tools a
    /// model needs to *reach* the rest (deferred built-ins, deferred MCP tools, stored output).
    public static let alwaysAllowed: Set<String> = [
        "tool_describe", "mcp_describe", "mcp_call", "mcp_resources", "recall_output", "exit_plan_mode",
    ]

    public init(tools: [Tool]) {
        var map: [String: String] = [:]
        for tool in tools { map[ToolCallRepair.canonicalName(tool.name)] = tool.parametersJsonSchema }
        self.schemas = map
    }

    /// An error the model can act on, or nil when the call is inside the scope.
    /// `promoted` is true for a tool promoted from a meta-tool catalog this turn.
    public func refusal(toolName: String, promoted: Bool = false) -> String? {
        let canonical = ToolCallRepair.canonicalName(toolName)
        if promoted || schemas[canonical] != nil || Self.alwaysAllowed.contains(canonical) { return nil }
        var message = "`\(toolName)` is not one of the tools offered in this request, so nothing was executed. Call only tools you were given"
        let near = schemas.keys.filter { $0.contains(canonical) || canonical.contains($0) }.sorted().prefix(3)
        if !near.isEmpty { message += " (did you mean " + near.map { "`\($0)`" }.joined(separator: ", ") + "?)" }
        message += ". Tools that are listed but not loaded come from `tool_describe`; MCP tools come from `mcp_describe` or can be run through `mcp_call`."
        return message
    }

    /// Argument errors for a call inside the scope, or nil when it is valid or has no schema here.
    /// Connector (`mcp__`) schemas are third-party and often incomplete, so they do not reject
    /// unknown keys unless the schema itself says so.
    public func argumentError(toolName: String, arguments: [String: Any]) -> String? {
        let canonical = ToolCallRepair.canonicalName(toolName)
        guard let raw = schemas[canonical], let data = raw.data(using: .utf8),
              let schema = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], !schema.isEmpty else { return nil }
        let errors = ToolArgumentValidator.validate(arguments, against: schema, rejectUnknownKeys: !canonical.hasPrefix("mcp__"))
        return ToolArgumentValidator.message(tool: toolName, errors: errors)
    }
}
