import Foundation
import SwiftOpenWorkCore

/// What a connector can do right now, in three steps a person can tell apart: configured (it is set up),
/// effective (nothing in the settings or credentials stops it) and callable (it is running and at least one
/// tool would actually be offered to the model). Pure, so the badge and the tools the model gets agree.
public struct MCPCapability: Sendable, Equatable {
    public var configured: Bool
    public var effective: Bool
    public var callable: Bool
    public var usableTools: Int
    public var totalTools: Int
    public var reason: String

    public static func evaluate(
        config: MCPServerConfig, report: MCPServerReport?,
        missingSecrets: [String]? = nil
    ) -> MCPCapability {
        let missing = missingSecrets ?? AgentSecrets.missing(in: config.headers.merging(config.env) { a, _ in a })
        let tools = report?.tools ?? []
        let usable = tools.filter { MCPToolGate.isToolEnabled(server: config, toolName: $0) }.count
        var reason = ""
        if !config.isEnabled { reason = "Disconnected" }
        else if !missing.isEmpty { reason = "Missing credential\(missing.count > 1 ? "s" : ""): \(missing.joined(separator: ", "))" }
        let effective = reason.isEmpty
        let running = report?.connected == true
        if effective && !running {
            if let error = report?.error { reason = "Not running: \(error.prefix(120))" }
            else if report?.status == .connecting { reason = "Starting" }
            else { reason = "Not started" }
        } else if effective && usable == 0 {
            reason = tools.isEmpty ? "The connector offers no tools" : "Every tool is turned off"
        }
        return MCPCapability(configured: true, effective: effective, callable: effective && running && usable > 0,
                             usableTools: usable, totalTools: tools.count, reason: reason)
    }
}
