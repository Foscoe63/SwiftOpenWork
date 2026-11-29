import XCTest
@testable import SwiftOpenWorkEngine
@testable import SwiftOpenWorkCore

final class MacAppsTests: XCTestCase {
    func testEveryMacToolHasAHandlerASchemaAndStartsOff() {
        for name in MacApps.toolNames.keys {
            XCTAssertNotNil(ToolHandlerRegistry.handlers[name], name)
            XCTAssertTrue(ToolCallRepair.builtInNames.contains(name), name)
            XCTAssertNotEqual(ToolSchemaCatalog.schemaJSON(for: name), #"{"type":"object","properties":{}}"#, name)
            let tool = ToolSchemaCatalog.parityDefaults.first { $0.name == name }
            XCTAssertNotNil(tool, name)
            XCTAssertFalse(tool?.isEnabled ?? true, "\(name) reads personal data, so it starts off")
        }
    }

    func testChangesRequireApprovalAndReadsDoNot() {
        for (name, route) in MacApps.toolNames {
            let action = route.action.isEmpty ? "play" : route.action
            let tool = ToolSchemaCatalog.parityDefaults.first { $0.name == name }
            XCTAssertEqual(tool?.requiresApproval, MacApps.isWrite(tool: route.tool, action: action), name)
        }
    }

    func testDatesParseInTheFormsAModelWrites() {
        XCTAssertNotNil(MacApps.parseDate("2026-12-01T14:30"))
        XCTAssertNotNil(MacApps.parseDate("2026-12-01 14:30"))
        XCTAssertNotNil(MacApps.parseDate("2026-12-01"))
        XCTAssertNil(MacApps.parseDate("next tuesday"))
    }

    func testNoteBodiesAreEscaped() {
        XCTAssertEqual(MacApps.htmlBody("a < b & c\nd"), "a &lt; b &amp; c<br>d")
    }
}
