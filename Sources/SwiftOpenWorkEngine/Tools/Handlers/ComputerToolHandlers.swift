import Foundation
import SwiftOpenWorkCore

// Computer control: see the screen, click, type, press keys and scroll.

extension ToolExecutionEngine {
    static let computerToolHandlers: [ToolRegistration] = [
        ToolRegistration([ComputerToolCatalog.screenshot]) { await $0.computerTool($1) },
        ToolRegistration(["computer_click"]) { await $0.computerTool($1) },
        ToolRegistration(["computer_type"]) { await $0.computerTool($1) },
        ToolRegistration(["computer_key"]) { await $0.computerTool($1) },
        ToolRegistration(["computer_scroll"]) { await $0.computerTool($1) },
    ]

    /// Why this call may not use the computer, or nil.
    ///
    /// Checked here, where every call ends up, because mods, Shortcuts and mocks reach the
    /// dispatcher without passing the agent loop's tool list or its approval prompt.
    static func computerRefusal(
        toolName: String, agent: Agent, depth: Int?, unattended: Bool, approved: () -> Bool
    ) -> String? {
        guard agent.computerControl == true else {
            return "Computer control is off for \(agent.name). It is a switch in the agent's settings."
        }
        guard depth == 0 else { return "Only the agent you are chatting with can use the computer, not sub-agents, mods or shortcuts." }
        guard ComputerToolCatalog.actionNames.contains(toolName) else { return nil }
        guard !unattended else { return "Nobody is at the Mac to approve this, so the mouse and keyboard are not used." }
        guard approved() else { return "This action was not approved, so nothing was done." }
        return nil
    }

    func computerTool(_ call: sending ToolCall) async -> ToolExecutionResult {
        let name = call.toolName
        let dict = call.dict
        let startTime = call.startTime
        let callId = call.callId
        let directory = Self.perceptionDirectory(for: call.workspace)
        let unattended = await MainActor.run { ToolApprovalManager.shared.isUnattended }
        if let refusal = Self.computerRefusal(
            toolName: name, agent: call.currentAgent, depth: AgentRunContext.current?.depth, unattended: unattended,
            approved: { callId.map { ApprovedCalls.consume($0) } ?? false }
        ) {
            return Self.failure(refusal, startTime)
        }

        func number(_ key: String) -> Double? {
            (dict[key] as? NSNumber)?.doubleValue ?? (dict[key] as? String).flatMap(Double.init)
        }
        func flag(_ key: String) -> Bool { (dict[key] as? Bool) ?? ((dict[key] as? String) == "true") }
        let screen = ComputerScreen.main
        func point(_ x: String, _ y: String) throws -> CGPoint {
            guard let px = number(x), let py = number(y), let result = screen.point(x: px, y: py) else {
                throw ComputerError("\(name) needs \(x) and \(y) inside the \(screen.pixelWidth)x\(screen.pixelHeight) screenshot.")
            }
            return result
        }

        func done(_ summary: String, _ image: URL) -> ToolExecutionResult {
            ToolExecutionResult(
                success: true,
                output: "\(summary)\nThe screenshot is attached: look at it. File: \(image.path)",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000,
                producedImages: [image.path]
            )
        }

        do {
            let summary: String
            switch name {
            case ComputerToolCatalog.screenshot:
                var region: CGRect?
                if let width = number("width"), let height = number("height") {
                    region = screen.region(x: number("x") ?? 0, y: number("y") ?? 0, width: width, height: height)
                    guard region != nil else { throw ComputerError("The region to enlarge must be at least 10x10 and on screen.") }
                }
                let image = try await ComputerControl.capture(region: region, to: directory)
                return done(region == nil
                    ? "Main display, \(screen.pixelWidth)x\(screen.pixelHeight). Click coordinates are pixels of this image."
                    : "Enlarged region. Click coordinates are still those of the full screenshot.", image)
            case "computer_click":
                let start = try point("x", "y")
                if dict["to_x"] != nil || dict["to_y"] != nil {
                    try await ComputerControl.drag(from: start, to: try point("to_x", "to_y"))
                    summary = "Dragged."
                } else {
                    try await ComputerControl.click(start, right: (dict["button"] as? String) == "right", double: flag("double"))
                    summary = "Clicked."
                }
            case "computer_type":
                let text = dict["text"] as? String ?? ""
                guard !text.isEmpty, text.count <= ComputerTyping.maxCharacters else {
                    throw ComputerError("computer_type needs text of 1 to \(ComputerTyping.maxCharacters) characters.")
                }
                try await ComputerControl.type(text)
                summary = "Typed \(text.count) characters."
            case "computer_key":
                let key = dict["key"] as? String ?? ""
                guard let chord = ComputerKeys.parse(key) else { throw ComputerError("Unknown key \"\(key)\".") }
                try await ComputerControl.press(chord)
                summary = "Pressed \(key)."
            case "computer_scroll":
                guard let amount = number("amount") else { throw ComputerError("computer_scroll needs an amount.") }
                try await ComputerControl.scroll(at: try point("x", "y"), amount: amount)
                summary = "Scrolled."
            default:
                throw ComputerError("Unknown computer tool \(name).")
            }
            // Give the app a moment to redraw before showing what the action did.
            try await Task.sleep(nanoseconds: 600_000_000)
            do {
                return done(summary, try await ComputerControl.capture(to: directory))
            } catch {
                return ToolExecutionResult(
                    success: true, output: "\(summary) No screenshot: \(error.localizedDescription)",
                    durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                )
            }
        } catch {
            return Self.failure(error.localizedDescription, startTime)
        }
    }
}
