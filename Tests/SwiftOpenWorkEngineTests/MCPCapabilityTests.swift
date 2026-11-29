import XCTest
@testable import SwiftOpenWorkEngine
import SwiftOpenWorkCore

final class MCPCapabilityTests: XCTestCase {
    private func config(enabled: Bool = true, disabledTools: [String] = []) -> MCPServerConfig {
        var c = MCPServerConfig(id: "c", name: "c", transportType: .httpSse, url: "https://s.example/mcp")
        c.isEnabled = enabled
        for t in disabledTools { MCPToolGate.setTool(false, named: t, in: &c) }
        return c
    }
    private func report(connected: Bool, tools: [String] = [], error: String? = nil, status: MCPServerStatus = .running) -> MCPServerReport {
        MCPServerReport(id: "c", name: "c", enabled: true, connected: connected, status: status, error: error, toolCount: tools.count, tools: tools, transport: "http", detail: "")
    }

    func testRunningWithAUsableToolIsCallable() {
        let c = MCPCapability.evaluate(config: config(disabledTools: ["b"]), report: report(connected: true, tools: ["a", "b"]), missingSecrets: [])
        XCTAssertTrue(c.callable); XCTAssertEqual(c.usableTools, 1); XCTAssertEqual(c.totalTools, 2)
    }
    func testDisconnectedIsConfiguredButNotEffective() {
        let c = MCPCapability.evaluate(config: config(enabled: false), report: report(connected: true, tools: ["a"]), missingSecrets: [])
        XCTAssertTrue(c.configured); XCTAssertFalse(c.effective); XCTAssertFalse(c.callable); XCTAssertEqual(c.reason, "Disconnected")
    }
    func testAMissingCredentialIsNamed() {
        let c = MCPCapability.evaluate(config: config(), report: nil, missingSecrets: ["GH_TOKEN"])
        XCTAssertFalse(c.effective); XCTAssertTrue(c.reason.contains("GH_TOKEN"))
    }
    func testEffectiveButFailedToStartIsNotCallable() {
        let c = MCPCapability.evaluate(config: config(), report: report(connected: false, error: "spawn failed", status: .crashed), missingSecrets: [])
        XCTAssertTrue(c.effective); XCTAssertFalse(c.callable); XCTAssertTrue(c.reason.contains("spawn failed"))
    }
    func testEveryToolOffIsEffectiveButNotCallable() {
        let c = MCPCapability.evaluate(config: config(disabledTools: ["a"]), report: report(connected: true, tools: ["a"]), missingSecrets: [])
        XCTAssertTrue(c.effective); XCTAssertFalse(c.callable); XCTAssertEqual(c.reason, "Every tool is turned off")
    }
}
