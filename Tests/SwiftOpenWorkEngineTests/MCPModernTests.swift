import XCTest
@testable import SwiftOpenWorkEngine
import SwiftOpenWorkCore

/// Answers every request from a closure, so the HTTP session can be driven without a network.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest, [String: Any]) -> (Int, [String: Any]))?
    nonisolated(unsafe) static var seen: [(headers: [String: String], body: [String: Any])] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: 4096); if n <= 0 { break }; data.append(buffer, count: n) }
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        Self.seen.append((request.allHTTPHeaderFields ?? [:], body))
        let (status, reply) = Self.handler?(request, body) ?? (500, [:])
        var out = reply
        out["jsonrpc"] = "2.0"; out["id"] = body["id"]
        let payload = (try? JSONSerialization.data(withJSONObject: out)) ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class MCPModernTests: XCTestCase {
    func testHeaderValuesAreBase64WrappedOnlyWhenNeeded() {
        XCTAssertEqual(MCPModern.encodeHeaderValue("plain value"), "plain value")
        XCTAssertEqual(MCPModern.encodeHeaderValue(" padded"), "=?base64?\(Data(" padded".utf8).base64EncodedString())?=")
        XCTAssertTrue(MCPModern.encodeHeaderValue("héllo").hasPrefix("=?base64?"))
        XCTAssertTrue(MCPModern.encodeHeaderValue("a\nb").hasPrefix("=?base64?"))
    }

    func testMetaDeclaresNoCapabilities() {
        let params = MCPModern.withMeta(["name": "x"])
        let meta = params["_meta"] as? [String: Any]
        XCTAssertEqual(meta?[MCPModern.versionKey] as? String, "2026-07-28")
        XCTAssertEqual((meta?[MCPModern.capabilitiesKey] as? [String: Any])?.count, 0)
    }

    func testXMcpHeaderIsMirroredAndInvalidAnnotationsRejected() {
        let schema: [String: Any] = ["type": "object", "properties": [
            "region": ["type": "string", "x-mcp-header": "Region"],
            "n": ["type": "integer"],
        ]]
        let headers = MCPModern.requestHeaders(
            method: "tools/call", params: ["name": "t", "arguments": ["region": "eu"]], inputSchema: schema
        )
        XCTAssertEqual(headers["Mcp-Param-Region"], "eu")
        XCTAssertEqual(headers["Mcp-Name"], "t")
        XCTAssertEqual(headers["Mcp-Method"], "tools/call")
        XCTAssertEqual(headers["MCP-Protocol-Version"], "2026-07-28")

        let number: [String: Any] = ["properties": ["x": ["type": "number", "x-mcp-header": "X"]]]
        XCTAssertNil(MCPModern.headerParams(inputSchema: number))
        let twice: [String: Any] = ["properties": ["a": ["type": "string", "x-mcp-header": "A"], "b": ["type": "string", "x-mcp-header": "a"]]]
        XCTAssertNil(MCPModern.headerParams(inputSchema: twice))
        let nested: [String: Any] = ["properties": ["l": ["type": "array", "items": ["type": "string", "x-mcp-header": "L"]]]]
        XCTAssertNil(MCPModern.headerParams(inputSchema: nested))
    }

    func testFallbackRules() {
        XCTAssertTrue(MCPModern.shouldFallBack(status: 400, errorCode: nil))
        XCTAssertTrue(MCPModern.shouldFallBack(status: 405, errorCode: -32601))
        XCTAssertFalse(MCPModern.shouldFallBack(status: 400, errorCode: MCPModern.unsupportedVersion))
        XCTAssertFalse(MCPModern.shouldFallBack(status: 500, errorCode: nil))
    }

    func testSSEDrain() {
        let drained = MCPModern.drainSSE(": keep-alive\n\ndata: {\"a\":1}\n\ndata: {\"b\"")
        XCTAssertEqual(drained.events, ["{\"a\":1}"])
        XCTAssertEqual(drained.rest, "data: {\"b\"")
    }

    private func httpConfig() -> MCPServerConfig {
        MCPServerConfig(id: "h", name: "h", transportType: .httpSse, url: "http://stub.test/mcp")
    }

    private func stubSession() -> MCPHTTPSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return MCPHTTPSession(config: httpConfig(), urlSession: URLSession(configuration: configuration))
    }

    func testHTTPModernServerGetsNoHandshakeAndNoSession() async throws {
        StubProtocol.seen = []
        StubProtocol.handler = { _, body in
            switch body["method"] as? String {
            case "server/discover":
                return (200, ["result": ["supportedVersions": ["2026-07-28"], "capabilities": ["tools": [String: Any]()], "instructions": "be nice"]])
            case "tools/list":
                return (200, ["result": ["tools": [["name": "ok", "inputSchema": ["type": "object"]],
                                                    ["name": "bad", "inputSchema": ["properties": ["x": ["type": "number", "x-mcp-header": "X"]]]]]]])
            default: return (404, [:])
            }
        }
        let session = stubSession()
        let tools = try await session.start()
        await session.stop()
        XCTAssertEqual(tools.map(\.name), ["ok"], "a tool with an invalid x-mcp-header is dropped")
        let instructions = await session.serverInstructions
        XCTAssertEqual(instructions, "be nice")
        let methods = StubProtocol.seen.compactMap { $0.body["method"] as? String }
        XCTAssertFalse(methods.contains("initialize"))
        XCTAssertFalse(methods.contains("notifications/initialized"))
        let list = StubProtocol.seen.first { ($0.body["method"] as? String) == "tools/list" }
        XCTAssertEqual(list?.headers["Mcp-Method"], "tools/list")
        XCTAssertNil(list?.headers["Mcp-Session-Id"])
        let meta = (list?.body["params"] as? [String: Any])?["_meta"] as? [String: Any]
        XCTAssertEqual(meta?[MCPModern.versionKey] as? String, "2026-07-28")
    }

    func testHTTPOlderServerFallsBackToInitialize() async throws {
        StubProtocol.seen = []
        StubProtocol.handler = { _, body in
            switch body["method"] as? String {
            case "initialize": return (200, ["result": ["protocolVersion": "2025-03-26", "capabilities": [String: Any]()]])
            case "tools/list": return (200, ["result": ["tools": [["name": "legacy"]]]])
            case "notifications/initialized": return (202, [:])
            default: return (400, ["error": ["code": -32600, "message": "unknown method"]])
            }
        }
        let session = stubSession()
        let tools = try await session.start()
        await session.stop()
        XCTAssertEqual(tools.map(\.name), ["legacy"])
        let methods = StubProtocol.seen.compactMap { $0.body["method"] as? String }
        XCTAssertEqual(methods.first, "server/discover")
        XCTAssertTrue(methods.contains("initialize"))
        let isModern = await session.isModern
        XCTAssertFalse(isModern)
    }

    // MARK: - stdio

    private func script(_ body: String) throws -> MCPServerConfig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-modern-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("server.py").path
        try body.write(toFile: path, atomically: true, encoding: .utf8)
        return MCPServerConfig(id: "s", name: "s", transportType: .stdio, command: "/usr/bin/python3", args: [path])
    }

    func testStdioModernServerIsDetectedAndCalled() async throws {
        let config = try script("""
        import sys, json
        for line in sys.stdin:
            m = json.loads(line)
            if 'id' not in m: continue
            meta = m.get('params', {}).get('_meta', {})
            ok = meta.get('io.modelcontextprotocol/protocolVersion') == '2026-07-28'
            r = None
            if m['method'] == 'server/discover': r = {'supportedVersions': ['2026-07-28'], 'capabilities': {'tools': {}}, 'instructions': 'hi'}
            elif m['method'] == 'tools/list': r = {'tools': [{'name': 'echo', 'inputSchema': {'type': 'object'}}]}
            elif m['method'] == 'tools/call': r = {'content': [{'type': 'text', 'text': 'echo:' + str(ok)}]}
            elif m['method'] == 'subscriptions/listen': continue
            sys.stdout.write(json.dumps({'jsonrpc': '2.0', 'id': m['id'], 'result': r or {}}) + '\\n'); sys.stdout.flush()
        """)
        let session = MCPModernStdioSession(config: config)
        let tools = try await session.start()
        XCTAssertEqual(tools.map(\.name), ["echo"])
        let out = try await session.callTool(name: "echo", arguments: [:])
        XCTAssertEqual(out, "echo:True", "every request carries the protocol version in _meta")
        let instructions = await session.serverInstructions
        XCTAssertEqual(instructions, "hi")
        await session.stop()
    }

    func testStdioOlderServerThrowsLegacy() async throws {
        let config = try script("""
        import sys, json
        for line in sys.stdin:
            m = json.loads(line)
            if 'id' in m:
                sys.stdout.write(json.dumps({'jsonrpc': '2.0', 'id': m['id'], 'error': {'code': -32601, 'message': 'Method not found'}}) + '\\n'); sys.stdout.flush()
        """)
        let session = MCPModernStdioSession(config: config)
        do {
            _ = try await session.start()
            XCTFail("expected a legacy signal")
        } catch is MCPModern.LegacyServer {
            let running = await session.isRunning
            XCTAssertFalse(running, "the probe process is stopped before the fallback")
        }
    }
}
