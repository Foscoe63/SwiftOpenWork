import XCTest
@testable import SwiftOpenWork
@testable import SwiftOpenWorkCore
@testable import SwiftOpenWorkStorage

/// Which requests carry the computer tools, through the real agent loop. The scripted model only
/// ever answers in text, so no tool runs and nothing touches the screen.
@MainActor
final class ComputerControlOfferTests: XCTestCase {

    private func offeredTools(computerControl: Bool, vision: Bool) async throws -> Set<String> {
        let server = ScriptedModelServer { _ in .text("done") }
        try server.start()
        defer { server.stop() }

        let provider = ModelProvider(
            id: "scripted", name: "Scripted", type: .cloud, kind: .custom, baseUrl: server.baseURL,
            models: [ModelInfo(id: "scripted", name: "scripted", providerId: "scripted", supportsVision: vision)]
        )
        let app = AppState()
        app.providers = [provider]
        app.selectedProviderId = "scripted"
        app.selectedModelId = "scripted"
        var agent = Agent(name: "Operator", systemPrompt: "You operate the computer.")
        agent.computerControl = computerControl ? true : nil
        app.agents.append(agent)
        app.selectedAgentId = agent.id
        defer { app.deleteAgent(agent) }

        app.createNewSession()
        app.sendMessage(text: "Open the settings window of the app in front and report what it shows.")
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if !app.isGenerating, !server.requests.isEmpty { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let request = try XCTUnwrap(server.requests.first { $0.system.contains("You operate the computer") })
        return Set(request.toolNames.filter { $0.hasPrefix("computer_") })
    }

    func testOnlyASwitchedOnAgentWithASeeingModelIsOfferedTheTools() async throws {
        let on = try await offeredTools(computerControl: true, vision: true)
        XCTAssertEqual(on, Set(ComputerToolCatalog.tools.map(\.name)))
        let off = try await offeredTools(computerControl: false, vision: true)
        XCTAssertEqual(off, [])
        let blind = try await offeredTools(computerControl: true, vision: false)
        XCTAssertEqual(blind, [])
    }
}
