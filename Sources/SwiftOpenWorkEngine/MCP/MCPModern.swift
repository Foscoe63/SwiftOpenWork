import Foundation

/// The stateless MCP protocol (revision 2026-07-28): no `initialize` handshake and no sessions.
/// Every request carries its protocol version and the client's capabilities in `_meta`, and over
/// HTTP they are mirrored into headers. Pure helpers, so they can be tested without a server.
public enum MCPModern {
    public static let version = "2026-07-28"
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public static let versionKey = "io.modelcontextprotocol/protocolVersion"
    public static let infoKey = "io.modelcontextprotocol/clientInfo"
    public static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"

    /// Error codes this revision reserves; a JSON-RPC error with one of them identifies a modern server.
    public static let headerMismatch = -32020
    public static let missingCapability = -32021
    public static let unsupportedVersion = -32022

    public static func isModernError(_ code: Int?) -> Bool {
        guard let code else { return false }
        return code == headerMismatch || code == missingCapability || code == unsupportedVersion
    }

    /// Thrown by a modern-first session when the server turned out to speak the older protocol,
    /// so the caller can fall back to the `initialize` handshake.
    public struct LegacyServer: Error {}

    // MARK: - _meta

    /// This client declares no optional capabilities: it does not answer sampling, elicitation or
    /// roots requests, so a conforming server never asks for them.
    public static func meta(extra: [String: Any] = [:]) -> [String: Any] {
        var meta: [String: Any] = [
            versionKey: version,
            infoKey: ["name": "SwiftOpenWork", "version": "1.0.0"],
            capabilitiesKey: MCPInput.currentCapabilities(),
        ]
        for (key, value) in extra { meta[key] = value }
        return meta
    }

    public static func withMeta(_ params: [String: Any]) -> [String: Any] {
        var out = params
        var merged = meta()
        for (key, value) in (params["_meta"] as? [String: Any]) ?? [:] { merged[key] = value }
        out["_meta"] = merged
        return out
    }

    // MARK: - Header mirroring

    /// Visible ASCII passes as-is; anything else (or padding, or the sentinel itself) is base64 wrapped.
    public static func encodeHeaderValue(_ value: String) -> String {
        let plain = value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
        let sentinel = value.hasPrefix("=?base64?") && value.hasSuffix("?=")
        if plain && value == value.trimmingCharacters(in: .whitespaces) && !sentinel { return value }
        return "=?base64?\(Data(value.utf8).base64EncodedString())?="
    }

    public struct HeaderParam: Equatable, Sendable {
        public let path: [String]
        public let header: String
    }

    private static let tokenChars = CharacterSet(charactersIn: "!#$%&'*+.^_`|~-")
        .union(.alphanumerics)

    private static func isToken(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { $0.isASCII && tokenChars.contains($0) }
    }

    /// `x-mcp-header` marks a tool parameter the server wants mirrored into an `Mcp-Param-{Name}`
    /// header. Valid only on a string/integer/boolean reached through `properties` keys alone, with
    /// a name that is a header token and unique case-insensitively. `nil` means the annotations
    /// are invalid and the tool must be dropped (not the whole list).
    public static func headerParams(inputSchema: [String: Any]) -> [HeaderParam]? {
        var found: [HeaderParam] = []
        var bad = false

        func containsAnnotation(_ node: Any) -> Bool {
            if let object = node as? [String: Any] {
                if object["x-mcp-header"] != nil { return true }
                return object.values.contains { containsAnnotation($0) }
            }
            if let array = node as? [Any] { return array.contains { containsAnnotation($0) } }
            return false
        }

        func walk(_ schema: [String: Any], _ path: [String]) {
            if bad { return }
            for key in ["items", "oneOf", "anyOf", "allOf", "not", "if", "then", "else", "prefixItems"] {
                if let sub = schema[key], containsAnnotation(sub) { bad = true; return }
            }
            let properties = schema["properties"] as? [String: Any] ?? [:]
            for (name, raw) in properties.sorted(by: { $0.key < $1.key }) {
                guard let property = raw as? [String: Any] else { continue }
                if let marker = property["x-mcp-header"] {
                    let type = (property["type"] as? String) ?? (property["type"] as? [String])?.first
                    guard let header = marker as? String, isToken(header),
                          let type, ["string", "integer", "boolean"].contains(type),
                          !found.contains(where: { $0.header.lowercased() == header.lowercased() }) else {
                        bad = true
                        return
                    }
                    found.append(HeaderParam(path: path + [name], header: header))
                }
                walk(property, path + [name])
            }
        }
        walk(inputSchema, [])
        return bad ? nil : found
    }

    /// The headers a request needs beyond Content-Type, Accept and Authorization.
    public static func requestHeaders(
        method: String, params: [String: Any], inputSchema: [String: Any]? = nil
    ) -> [String: String] {
        var headers = ["MCP-Protocol-Version": version, "Mcp-Method": method]
        let name: String?
        switch method {
        case "tools/call", "prompts/get": name = params["name"] as? String
        case "resources/read": name = params["uri"] as? String
        default: name = nil
        }
        if let name { headers["Mcp-Name"] = encodeHeaderValue(name) }
        if method == "tools/call", let inputSchema, let mirrored = headerParams(inputSchema: inputSchema) {
            for item in mirrored {
                var value: Any? = params["arguments"]
                for key in item.path { value = (value as? [String: Any])?[key] }
                guard let value, !(value is NSNull) else { continue }
                let text: String
                if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                    text = number.boolValue ? "true" : "false"
                } else {
                    text = "\(value)"
                }
                headers["Mcp-Param-\(item.header)"] = encodeHeaderValue(text)
            }
        }
        return headers
    }

    // MARK: - Era detection

    public struct Discovery: Sendable {
        public let supportedVersions: [String]
        public let instructions: String?
        public let hasPrompts: Bool
        public let hasResources: Bool
    }

    /// A modern `server/discover` result, or nil when the reply is not one (the server is older).
    public static func parseDiscover(_ result: [String: Any]) -> Discovery? {
        guard let versions = result["supportedVersions"] as? [String], versions.contains(version) else { return nil }
        let capabilities = result["capabilities"] as? [String: Any] ?? [:]
        return Discovery(
            supportedVersions: versions,
            instructions: result["instructions"] as? String,
            hasPrompts: capabilities["prompts"] != nil,
            hasResources: capabilities["resources"] != nil
        )
    }

    /// Over HTTP an older server answers a request it cannot parse with one of these statuses.
    /// A recognised modern error body means the server is modern and the request was at fault.
    public static func shouldFallBack(status: Int, errorCode: Int?) -> Bool {
        if isModernError(errorCode) { return false }
        return [400, 404, 405, 406, 415].contains(status)
    }

    /// Drops tools whose `x-mcp-header` annotations are invalid (modern HTTP only).
    public static func usable(_ tools: [MCPToolDefinition]) -> [MCPToolDefinition] {
        tools.filter { tool in
            guard let json = tool.inputSchemaJson, json.contains("x-mcp-header"),
                  let data = json.data(using: .utf8),
                  let schema = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return true }
            return headerParams(inputSchema: schema) != nil
        }
    }

    // MARK: - SSE

    /// Splits buffered text into complete events' data payloads, returning the unfinished tail.
    public static func drainSSE(_ buffer: String) -> (events: [String], rest: String) {
        var events: [String] = []
        var rest = buffer.replacingOccurrences(of: "\r\n", with: "\n")
        while let range = rest.range(of: "\n\n") {
            let raw = String(rest[rest.startIndex..<range.lowerBound])
            rest = String(rest[range.upperBound...])
            let data = raw.components(separatedBy: "\n")
                .filter { $0.hasPrefix("data:") }
                .map { line -> String in
                    var value = String(line.dropFirst(5))
                    if value.hasPrefix(" ") { value.removeFirst() }
                    return value
                }
                .joined(separator: "\n")
            if !data.isEmpty { events.append(data) }
        }
        return (events, rest)
    }

    /// Reads an SSE stream byte by byte and hands each complete event's data to `handle`. `AsyncBytes.lines`
    /// drops blank lines, and a blank line is what ends an event, so it cannot be used for this.
    /// `handle` returns true to stop reading.
    public static func forEachEvent<S: AsyncSequence>(
        in bytes: S, isolation: isolated (any Actor)? = #isolation, _ handle: (String) async -> Bool
    ) async throws where S.Element == UInt8 {
        var line: [UInt8] = []
        var data: [String] = []
        for try await byte in bytes {
            if byte != 10 { line.append(byte); continue }
            if line.last == 13 { line.removeLast() }
            let text = String(decoding: line, as: UTF8.self)
            line.removeAll(keepingCapacity: true)
            if text.isEmpty {
                if !data.isEmpty {
                    let event = data.joined(separator: "\n")
                    data.removeAll()
                    if await handle(event) { return }
                }
            } else if text.hasPrefix("data:") {
                var value = String(text.dropFirst(5))
                if value.hasPrefix(" ") { value.removeFirst() }
                data.append(value)
            }
        }
        if !data.isEmpty { _ = await handle(data.joined(separator: "\n")) }
    }
}
