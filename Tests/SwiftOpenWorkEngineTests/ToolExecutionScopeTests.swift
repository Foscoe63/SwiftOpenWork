import XCTest
import SwiftOpenWorkCore
@testable import SwiftOpenWorkEngine

final class ToolExecutionScopeTests: XCTestCase {
    private func tool(_ name: String, _ schema: String = "{}") -> Tool {
        Tool(id: name, name: name, displayName: name, description: "", category: .custom, parametersJsonSchema: schema)
    }

    // MARK: Scope

    func testCallOutsideTheRequestIsRefused() {
        let scope = ToolExecutionScope(tools: [tool("file_read")])
        XCTAssertNil(scope.refusal(toolName: "file_read"))
        XCTAssertNil(scope.refusal(toolName: "read_file"), "an alias of an offered tool is in scope")
        let refused = scope.refusal(toolName: "terminal_command")
        XCTAssertNotNil(refused)
        XCTAssertTrue(refused!.contains("not one of the tools offered"))
        XCTAssertNotNil(scope.refusal(toolName: "totally_made_up"))
    }

    func testToolLeftOverFromAnEarlierTurnIsRefused() {
        let turn1 = ToolExecutionScope(tools: [tool("file_read"), tool("git_commit")])
        let turn2 = ToolExecutionScope(tools: [tool("file_read")])
        XCTAssertNil(turn1.refusal(toolName: "git_commit"))
        XCTAssertNotNil(turn2.refusal(toolName: "git_commit"))
    }

    func testDeferredAndPromotedToolsStayCallable() {
        let scope = ToolExecutionScope(tools: [tool("file_read")])
        for name in ["mcp_call", "mcp_describe", "tool_describe"] { XCTAssertNil(scope.refusal(toolName: name), name) }
        XCTAssertNil(scope.refusal(toolName: "mcp__gh__list", promoted: true))
        XCTAssertNotNil(scope.refusal(toolName: "mcp__gh__list"), "an unloaded, unpromoted MCP tool is a guess")
        let loaded = ToolExecutionScope(tools: [tool("mcp__gh__list")])
        XCTAssertNil(loaded.refusal(toolName: "mcp__gh__list"))
    }

    // MARK: Validation

    private let schema = #"""
    {"type":"object","required":["path","mode"],"properties":{
      "path":{"type":"string"},"mode":{"type":"string","enum":["r","w"]},"n":{"type":"integer"},
      "opts":{"type":"object","required":["deep"],"properties":{"deep":{"type":"boolean"}}},
      "tags":{"type":"array","items":{"type":"string"}}}}
    """#

    func testValidCallPasses() {
        let scope = ToolExecutionScope(tools: [tool("t", schema)])
        XCTAssertNil(scope.argumentError(toolName: "t", arguments: ["path": "a", "mode": "r", "n": 2, "opts": ["deep": true], "tags": ["x"]]))
    }

    func testErrorsNameTheField() throws {
        let scope = ToolExecutionScope(tools: [tool("t", schema)])
        let msg = try XCTUnwrap(scope.argumentError(toolName: "t", arguments: [
            "mode": "x", "n": 1.5, "opts": [String: Any](), "tags": ["a", 3], "extra": 1,
        ]))
        for expected in ["path: required", "mode: must be one of", "n: expected integer", "opts.deep: required", "tags[1]: expected string", "extra: unknown field"] {
            XCTAssertTrue(msg.contains(expected), "missing “\(expected)” in:\n\(msg)")
        }
    }

    func testBooleanIsNotAnInteger() {
        let scope = ToolExecutionScope(tools: [tool("t", #"{"type":"object","properties":{"n":{"type":"integer"}}}"#)])
        XCTAssertNotNil(scope.argumentError(toolName: "t", arguments: ["n": true]))
    }

    func testConnectorSchemasAllowUnknownKeysUnlessClosed() {
        let open = ToolExecutionScope(tools: [tool("mcp__s__t", #"{"type":"object","properties":{"a":{"type":"string"}}}"#)])
        XCTAssertNil(open.argumentError(toolName: "mcp__s__t", arguments: ["a": "x", "b": 1]))
        let closed = ToolExecutionScope(tools: [tool("mcp__s__t", #"{"type":"object","additionalProperties":false,"properties":{"a":{"type":"string"}}}"#)])
        XCTAssertNotNil(closed.argumentError(toolName: "mcp__s__t", arguments: ["a": "x", "b": 1]))
    }

    func testEmptySchemaAcceptsAnything() {
        let scope = ToolExecutionScope(tools: [tool("t")])
        XCTAssertNil(scope.argumentError(toolName: "t", arguments: ["anything": 1]))
    }

    func testEngineRefusesOutOfScopeAndInvalidCallsBeforeRunning() async {
        let root = NSTemporaryDirectory() + "scope-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let workspace = Workspace(name: "Test", folderPath: root)
        let provider = ModelProvider(name: "p", type: .local, kind: .ollama)
        let model = ModelInfo(id: "m", name: "m", providerId: provider.id, costPer1kPrompt: 0, costPer1kCompletion: 0)
        let scope = ToolExecutionScope(tools: [tool("file_read", ToolSchemaCatalog.schemaJSON(for: "file_read"))])
        let frame = AgentRunContext.Frame(provider: provider, model: model, depth: 0, scope: scope)
        func run(_ name: String, _ json: String) async -> ToolExecutionResult {
            await AgentRunContext.$current.withValue(frame) {
                await ToolExecutionEngine.shared.execute(toolName: name, argumentsJson: json, workspace: workspace, currentAgent: Agent(name: "Test"))
            }
        }
        let outside = await run("file_write", #"{"path":"x.txt","content":"hi"}"#)
        XCTAssertFalse(outside.success)
        XCTAssertTrue((outside.error ?? "").contains("not one of the tools offered"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/x.txt"), "a refused call must not run")
        let invalid = await run("file_read", #"{"path":42,"bogus":1}"#)
        XCTAssertFalse(invalid.success)
        XCTAssertTrue((invalid.error ?? "").contains("Invalid arguments"), invalid.error ?? "")
    }
}
