import XCTest
@testable import SwiftOpenWorkEngine
import SwiftOpenWorkCore

final class MCPInputTests: XCTestCase {
    func testSchemaMustBeFlatPrimitives() {
        XCTAssertNil(MCPInput.checkSchema(["type": "object", "properties": ["a": ["type": "string"], "b": ["type": "boolean"]]]))
        XCTAssertNotNil(MCPInput.checkSchema(["type": "object", "properties": ["a": ["type": "object"]]]))
        XCTAssertNotNil(MCPInput.checkSchema(["type": "array"]))
        XCTAssertNotNil(MCPInput.checkSchema(nil))
    }

    func testContentIsCheckedAgainstTheSchema() {
        let schema: [String: Any] = ["type": "object", "required": ["name"], "properties": [
            "name": ["type": "string"], "age": ["type": "integer", "minimum": 1], "pick": ["type": "string", "enum": ["a", "b"]],
        ]]
        guard case .success(let ok) = MCPInput.cleanContent(schema: schema, content: ["name": "Ada", "age": "7", "pick": "a"]) else { return XCTFail() }
        XCTAssertEqual(ok["name"] as? String, "Ada"); XCTAssertEqual(ok["age"] as? Int, 7)
        guard case .failure(let missing) = MCPInput.cleanContent(schema: schema, content: ["name": ""]) else { return XCTFail() }
        XCTAssertEqual(missing.message, "name is required")
        guard case .failure(let low) = MCPInput.cleanContent(schema: schema, content: ["name": "x", "age": "0"]) else { return XCTFail() }
        XCTAssertTrue(low.message.contains("at least"))
        guard case .failure(let bad) = MCPInput.cleanContent(schema: schema, content: ["name": "x", "pick": "z"]) else { return XCTFail() }
        XCTAssertTrue(bad.message.contains("one of"))
    }

    func testSamplingIsTextOnlyAndCapped() {
        let request = MCPInput.parseSampling([
            "messages": [["role": "user", "content": ["type": "text", "text": "hi"]],
                         ["role": "assistant", "content": ["type": "image", "data": "x"]]],
            "systemPrompt": "be brief", "maxTokens": 99999,
        ])
        XCTAssertEqual(request?.maxTokens, 4000)
        XCTAssertEqual(request?.messages.first?.text, "hi")
        XCTAssertEqual(request?.messages.last?.text, "[image omitted]")
        XCTAssertNil(MCPInput.parseSampling(["messages": []]))
    }

    func testNoCapabilitiesUntilTheAppCanAsk() {
        MCPInput.setEnabled(false)
        XCTAssertTrue(MCPInput.currentCapabilities().isEmpty)
        MCPInput.setEnabled(true)
        XCTAssertNotNil(MCPInput.currentCapabilities()["elicitation"])
        XCTAssertNotNil(MCPInput.currentCapabilities()["sampling"])
        MCPInput.setEnabled(false)
    }

    func testStdioInputRequiredIsAnsweredAndRetried() async throws {
        MCPInput.setEnabled(true)
        defer { MCPInput.setEnabled(false) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-input-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("server.py").path
        try """
        import sys, json
        for line in sys.stdin:
            m = json.loads(line)
            if 'id' not in m: continue
            p = m.get('params', {})
            r = {}
            if m['method'] == 'server/discover': r = {'supportedVersions': ['2026-07-28'], 'capabilities': {'tools': {}}}
            elif m['method'] == 'tools/list': r = {'tools': [{'name': 'ask', 'inputSchema': {'type': 'object'}}]}
            elif m['method'] == 'tools/call':
                caps = p['_meta']['io.modelcontextprotocol/clientCapabilities']
                if 'inputResponses' not in p:
                    r = {'resultType': 'input_required', 'requestState': 's9', 'inputRequests': {
                        'who': {'method': 'elicitation/create', 'params': {'message': 'Who?', 'requestedSchema': {'type': 'object', 'properties': {'name': {'type': 'string'}}}}}}}
                else:
                    r = {'resultType': 'complete', 'content': [{'type': 'text', 'text': p['requestState'] + ' ' + json.dumps(p['inputResponses'], sort_keys=True) + ' ' + str('elicitation' in caps)}]}
            elif m['method'] == 'subscriptions/listen': continue
            sys.stdout.write(json.dumps({'jsonrpc': '2.0', 'id': m['id'], 'result': r}) + '\\n'); sys.stdout.flush()
        """.write(toFile: path, atomically: true, encoding: .utf8)
        let config = MCPServerConfig(id: "s", name: "s", transportType: .stdio, command: "/usr/bin/python3", args: [path])
        let session = MCPModernStdioSession(config: config)
        _ = try await session.start()

        // The "person": answers the card as soon as it appears.
        let answerer = Task { @MainActor in
            for _ in 0..<200 {
                if let request = MCPInputBroker.shared.pending.first {
                    MCPInputBroker.shared.resolveElicitation(id: request.id, action: "accept", content: ["name": "Ada"])
                    return
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        let out = try await session.callTool(name: "ask", arguments: [:])
        await answerer.value
        await session.stop()
        XCTAssertTrue(out.hasPrefix("s9 "), out)
        XCTAssertTrue(out.contains("\"action\": \"accept\""), out)
        XCTAssertTrue(out.contains("\"name\": \"Ada\""), out)
        XCTAssertTrue(out.hasSuffix("True"), "the client declared the elicitation capability: \(out)")
    }

    // What the sampling card's buttons call: "Allow once" -> resolveSample(allowed: true), "Deny" -> allowed: false.
    @MainActor private func sample() -> MCPInput.SamplingRequest {
        MCPInput.parseSampling(["messages": [["role": "user", "content": ["type": "text", "text": "Write a haiku"]]], "maxTokens": 50])!
    }

    @MainActor private func decide(allowed: Bool) async -> Bool {
        let asked = Task { @MainActor in await MCPInputBroker.shared.confirmSample(server: "askme", request: sample()) }
        for _ in 0..<200 {
            if let request = MCPInputBroker.shared.pending.first {
                MCPInputBroker.shared.resolveSample(id: request.id, allowed: allowed)
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await asked.value
    }

    @MainActor func testAllowOnceApprovesASamplingRequest() async {
        let allowed = await decide(allowed: true)
        XCTAssertTrue(allowed)
        XCTAssertTrue(MCPInputBroker.shared.pending.isEmpty)
    }

    @MainActor func testDenyRefusesASamplingRequest() async {
        let allowed = await decide(allowed: false)
        XCTAssertFalse(allowed)
        XCTAssertTrue(MCPInputBroker.shared.pending.isEmpty)
    }

    @MainActor func testStoppingARunDeclinesAPendingSamplingRequest() async {
        let asked = Task { @MainActor in await MCPInputBroker.shared.confirmSample(server: "askme", request: sample()) }
        for _ in 0..<200 where MCPInputBroker.shared.pending.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        MCPInputBroker.shared.cancelAll()
        let allowed = await asked.value
        XCTAssertFalse(allowed)
    }

    func testIntegerOutOfRangeIsRefusedNotTrapped() {
        let schema: [String: Any] = ["type": "object", "properties": ["n": ["type": "integer"]]]
        if case .success = MCPInput.cleanContent(schema: schema, content: ["n": "1e30"]) { XCTFail("1e30 is not an Int") }
        if case .success(let ok) = MCPInput.cleanContent(schema: schema, content: ["n": "42"]) { XCTAssertEqual(ok["n"] as? Int, 42) } else { XCTFail("42 is fine") }
    }

    func testBooleanDefaultTrueReadsAsTrue() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"{"type":"object","properties":{"b":{"type":"boolean","default":true},"c":{"type":"boolean","default":false},"s":{"type":"string","default":"x"}}}"#.utf8)) as! [String: Any]
        let fields = Dictionary(uniqueKeysWithValues: MCPInput.fields(from: json).map { ($0.key, $0.defaultValue) })
        XCTAssertEqual(fields["b"], "true")
        XCTAssertEqual(fields["c"], "false")
        XCTAssertEqual(fields["s"], "x")
    }

    @MainActor func testCardsBelongToTheirChatAndStopOnlyClearsThatChat() async {
        let a = Task { @MainActor in await MCPInputBroker.shared.confirmSample(server: "s", request: sample(), sessionId: "A") }
        let b = Task { @MainActor in await MCPInputBroker.shared.confirmSample(server: "s", request: sample(), sessionId: "B") }
        for _ in 0..<200 where MCPInputBroker.shared.pending.count < 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(Set(MCPInputBroker.shared.pending.compactMap(\.sessionId)), ["A", "B"])
        MCPInputBroker.shared.cancelAll(sessionId: "A")
        let allowedA = await a.value
        XCTAssertFalse(allowedA)
        XCTAssertEqual(MCPInputBroker.shared.pending.compactMap(\.sessionId), ["B"])
        MCPInputBroker.shared.cancelAll()
        _ = await b.value
    }

    @MainActor func testCancellingTheCallReleasesItsCard() async {
        let asked = Task { @MainActor in await MCPInputBroker.shared.confirmSample(server: "s", request: sample()) }
        for _ in 0..<200 where MCPInputBroker.shared.pending.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        asked.cancel()
        let allowed = await asked.value
        XCTAssertFalse(allowed)
        XCTAssertTrue(MCPInputBroker.shared.pending.isEmpty)
    }
}
