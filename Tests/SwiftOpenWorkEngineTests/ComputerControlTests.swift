import XCTest
@testable import SwiftOpenWorkCore
@testable import SwiftOpenWorkEngine

/// The gates and the arithmetic of computer control. Nothing here posts an event or captures the
/// screen: a test that types would type into whatever the person is using.
final class ComputerControlTests: XCTestCase {

    private func agent(on: Bool) -> Agent {
        var agent = Agent(name: "Tester")
        agent.computerControl = on ? true : nil
        return agent
    }

    private func refusal(_ tool: String, on: Bool = true, depth: Int? = 0, unattended: Bool = false, approved: Bool = true) -> String? {
        ToolExecutionEngine.computerRefusal(toolName: tool, agent: agent(on: on), depth: depth, unattended: unattended, approved: { approved })
    }

    func testOffByDefaultAndForAgentsSavedEarlier() throws {
        XCTAssertNil(Agent(name: "New").computerControl)
        let saved = try JSONEncoder().encode(Agent(name: "Old"))
        XCTAssertNil(try JSONDecoder().decode(Agent.self, from: saved).computerControl)
    }

    func testTheToolsAreNotInTheCatalogEveryAgentGets() {
        var tools: [Tool] = []
        _ = ToolSchemaCatalog.ensureParityTools(in: &tools)
        XCTAssertFalse(tools.contains { $0.name.hasPrefix("computer_") })
    }

    func testEveryGate() {
        for tool in ComputerToolCatalog.actionNames {
            XCTAssertNil(refusal(tool))
            XCTAssertNotNil(refusal(tool, on: false))
            XCTAssertNotNil(refusal(tool, depth: 1), "a sub-agent")
            XCTAssertNotNil(refusal(tool, depth: nil), "a mod or shortcut")
            XCTAssertNotNil(refusal(tool, unattended: true))
            XCTAssertNotNil(refusal(tool, approved: false))
        }
        XCTAssertNil(refusal(ComputerToolCatalog.screenshot, approved: false))
        XCTAssertNotNil(refusal(ComputerToolCatalog.screenshot, on: false))
    }

    @MainActor
    func testActionsAlwaysAskAndPlanModeBlocksThem() {
        var settings = AppSettings()
        settings.terminalSafetyLevel = .allowEverything
        for tool in ComputerToolCatalog.actionNames {
            XCTAssertNotNil(AgentRunner.approvalReason(toolName: tool, argumentsJson: "{}", settings: settings), tool)
            XCTAssertTrue(ToolCallRepair.isBlockedInPlanMode(tool), tool)
            XCTAssertFalse(AgentRunner.isParallelSafe(tool), tool)
        }
        XCTAssertFalse(ToolCallRepair.isBlockedInPlanMode(ComputerToolCatalog.screenshot))
    }

    func testKeys() {
        XCTAssertEqual(ComputerKeys.parse("cmd+s"), ComputerKeys.Chord(key: "s", command: true))
        XCTAssertEqual(ComputerKeys.parse("cmd+-")?.key, "-")
        XCTAssertEqual(ComputerKeys.parse("cmd++"), ComputerKeys.Chord(key: "=", command: true, shift: true))
        XCTAssertNil(ComputerKeys.parse("nonsense"))
        XCTAssertNil(ComputerKeys.parse("hyper+a"))
        XCTAssertNil(ComputerKeys.parse(""))
        for shortcut in ["cmd+q", "cmd+w", "cmd+shift+q", "ctrl+cmd+q", "cmd+option+escape"] {
            XCTAssertNotNil(ComputerKeys.parse(shortcut).flatMap(ComputerKeys.refusal), shortcut)
        }
        XCTAssertNil(ComputerKeys.parse("cmd+space").flatMap(ComputerKeys.refusal))
    }

    func testTypingKeepsEmojiWholeAndSendsReturnAsAKey() {
        let text = String(repeating: "👨‍👩‍👧‍👦", count: 5)
        let pieces = ComputerTyping.pieces(text + "\n")
        let typed = pieces.compactMap { piece -> String? in if case .text(let run) = piece { return run }; return nil }
        XCTAssertEqual(typed.joined(), text)
        XCTAssertTrue(typed.allSatisfy { $0.utf16.count <= 20 })
        XCTAssertEqual(pieces.last, .key(36))
    }

    func testScreenshotPixelsMapToDisplayPoints() {
        let screen = ComputerScreen(width: 2912, height: 1638)
        XCTAssertEqual(screen.pixelWidth, 1456)
        XCTAssertEqual(screen.pixelHeight, 819)
        XCTAssertEqual(screen.point(x: 100, y: 50), CGPoint(x: 200, y: 100))
        XCTAssertNil(screen.point(x: 1456, y: 0))
        XCTAssertNil(screen.point(x: -1, y: 0))
        XCTAssertEqual(screen.region(x: 10, y: 10, width: 100, height: 50), CGRect(x: 20, y: 20, width: 200, height: 100))
        XCTAssertNil(screen.region(x: 0, y: 0, width: 2, height: 2))
    }
}
