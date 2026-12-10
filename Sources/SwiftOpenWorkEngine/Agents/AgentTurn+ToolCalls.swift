import Foundation
import SwiftOpenWorkCore
import SwiftOpenWorkStorage

@MainActor
extension AgentTurn {
    // MARK: - Tool calls

    /// Run the step's calls in order and feed the results back.
    func runToolCalls(_ step: StreamedStep, _ pendingCallsToExecute: [PendingCall]) async -> StepOutcome {
        let turnTextBefore = step.turnTextBefore
        let thinkingCollector = step.thinkingCollector
        // The step as the model produced it: its text, then the calls it made. Results
        // follow, each answering its call by id. This used to be appended *after* the
        // results and held the whole turn's text, so the model read its narration out of
        // order and once more per step.
        workingMessages.append(ChatMessage(
            sessionId: session.id,
            role: .assistant,
            content: accumulator.stepText(from: turnTextBefore.count),
            toolCalls: pendingCallsToExecute.map {
                ToolCallInfo(
                    id: $0.id,
                    toolName: $0.tool,
                    argumentsJson: AgentRunner.sanitizeToolArgumentsJson(toolName: $0.tool, argumentsJson: $0.args)
                )
            },
            // The model's own thinking for this step, verbatim: Claude needs it back with
            // the tool results or its reasoning starts over each round.
            thinkingBlocks: thinkingCollector.snapshot()
        ))
        // Hide "Let me check…" preamble once tools are underway.
        accumulator.hideTurnNarration(beforeLength: turnTextBefore.count)
        // Notes for the model that arise while tools run. They wait until every result is in:
        // a message between a call's results breaks the call/result pairing providers require.
        var notesAfterResults: [ChatMessage] = []
        succeededCallsThisStep = 0
        var prefetched = startLeadingReads(pendingCallsToExecute)
        defer { prefetched.values.forEach { $0.cancel() } }
        for queued in pendingCallsToExecute {
            let stop = await runCall(queued, prefetched: &prefetched, notesAfterResults: &notesAfterResults)
            if stop { return .endTurn }
        }
        if halted { return .endTurn }
        if unproductiveStreak == Self.unproductiveNudgeAt {
            notesAfterResults.append(ChatMessage(
                sessionId: session.id, role: .user,
                content: "[System] The last \(unproductiveStreak) tool calls all failed or found nothing. Stop searching: say what is blocking you, or change approach. Do not install software or retry variations."
            ))
        }
        if let nudge = batchingNudge(for: pendingCallsToExecute) { notesAfterResults.append(nudge) }
        finishToolRound(notesAfterResults)
        return .nextStep
    }

    func startLeadingReads(_ toolQueue: [PendingCall]) -> [String: Task<ToolExecutionResult, Never>] {
        let workspace = self.workspace
        let agent = self.agent
        // Start the leading run of read-only calls together. Each still passes through every
        // guard below in order (approval, repeat breakers, unchanged-read notes) and only its
        // execution is taken from here, so the bookkeeping is the same as a serial run. The run
        // ends at the first call that is not read-only: later reads may depend on its effect.
        //
        // Sub-agents join the run when a step delegates more than one task. Each works in its
        // own worktree, so they cannot write over each other, and three delegations used to
        // take three times as long for no reason. On a local model they stay in order: the
        // engine runs one generation at a time, so starting them together gains nothing.
        var prefetched: [String: Task<ToolExecutionResult, Never>] = [:]
        let spawnsRunTogether = AgentRunner.spawnsRunTogether(toolQueue.map(\.tool), provider: provider)
        var spawnsStarted = 0
        let leadingReads = toolQueue.prefix { call in
            let isSpawn = AgentRunner.canonicalToolName(call.tool) == "agent_spawn"
            if isSpawn {
                guard spawnsRunTogether, spawnsStarted < AgentRunner.maxParallelSubAgents else { return false }
            } else if !AgentRunner.isParallelSafe(call.tool) {
                return false
            }
            let ok = !disabledToolNames.contains(AgentRunner.canonicalToolName(call.tool))
                && AgentRunner.approvalReason(
                    toolName: call.tool,
                    argumentsJson: AgentRunner.sanitizeToolArgumentsJson(toolName: call.tool, argumentsJson: call.args),
                    settings: loadedSettings,
                    sessionId: session.id,
                    workspaceRoot: workspace.folderPath
                ) == nil
            if ok && isSpawn { spawnsStarted += 1 }
            return ok
        }
        if leadingReads.count > 1 {
            let frame = AgentRunContext.Frame(
                provider: provider, model: model, depth: 0, sessionId: session.id,
                reasoningEffort: effectiveReasoningEffort,
                scope: ToolExecutionScope(tools: availableTools)
            )
            for call in leadingReads {
                let args = AgentRunner.sanitizeToolArgumentsJson(toolName: call.tool, argumentsJson: call.args)
                let name = call.tool
                let id = call.id
                // A sub-agent runs for minutes, so its card shows from the start, not only once
                // the ones before it have finished.
                if AgentRunner.canonicalToolName(name) == "agent_spawn" {
                    accumulator.updateToolCall(ToolCallInfo(id: id, toolName: name, argumentsJson: args, status: .running))
                }
                prefetched[id] = Task {
                    await AgentRunContext.$current.withValue(frame) {
                        await ToolExecutionEngine.shared.execute(
                            toolName: name,
                            argumentsJson: args,
                            workspace: workspace,
                            currentAgent: agent,
                            callId: id
                        )
                    }
                }
            }
        }
        return prefetched
    }

    /// One call, from its gates to the result message. True when the turn has to stop.
    func runCall(
        _ queued: PendingCall,
        prefetched: inout [String: Task<ToolExecutionResult, Never>],
        notesAfterResults: inout [ChatMessage]
    ) async -> Bool {
        let callId = queued.id
        let toolName = queued.tool
        var argsJson = AgentRunner.sanitizeToolArgumentsJson(
            toolName: toolName,
            argumentsJson: queued.args
        )

        do {
            try Task.checkCancellation()
        } catch {
            accumulator.setHalt(reason: "stopped", text: "Generation stopped.")
            halted = true
            return true
        }

        var callInfo = ToolCallInfo(
            id: callId,
            toolName: toolName,
            argumentsJson: argsJson,
            status: .running
        )

        guard await passesGates(callId: callId, toolName: toolName, argsJson: argsJson, callInfo: &callInfo) else {
            return false
        }
        guard let stuckNudge = repeatNudge(toolName: toolName, argsJson: argsJson) else { return true }

        let startTool = CFAbsoluteTimeGetCurrent()
        let outcome = await execute(
            callId: callId, toolName: toolName, argsJson: &argsJson, callInfo: &callInfo, prefetched: &prefetched
        )
        if outcome.success { succeededCallsThisStep += 1 }
        let resultOutput = outcome.output
        let resultSuccess = outcome.success
        let resultError = outcome.error
        let producedImages = outcome.producedImages
        noteReadsAndFailures(callId: callId, toolName: toolName, argsJson: argsJson, outcome: outcome)

        let processed = ToolResultPipeline.process(resultOutput, toolName: toolName, sessionId: session.id)
        if let notice = processed.notice {
            accumulator.appendNotice(notice)
        }

        callInfo.status = resultSuccess ? .success : .error
        callInfo.resultOutput = processed.text + stuckNudge
        callInfo.errorMessage = resultError
        callInfo.durationMs = (CFAbsoluteTimeGetCurrent() - startTool) * 1000
        accumulator.updateToolCall(callInfo)

        completionLog.record(toolName: toolName, argumentsJson: argsJson, success: resultSuccess)
        noteProgress(toolName: toolName, outcome: outcome)
        await offerToolsTheCallUnlocked(
            toolName: toolName, argsJson: argsJson, outcome: outcome, notesAfterResults: &notesAfterResults
        )

        let toolMsg = ChatMessage(
            id: callId,
            sessionId: session.id,
            role: .tool,
            content: processed.text + stuckNudge,
            // Images the tool produced ride along on the message, so the provider can
            // hand them to the model rather than the model reading a path it cannot open.
            attachments: producedImages.map { path in
                MessageAttachment(
                    name: (path as NSString).lastPathComponent,
                    path: path,
                    sizeBytes: ImageTransport.fileSize(atPath: path),
                    mimeType: "image/png"
                )
            }
        )
        workingMessages.append(toolMsg)
        return false
    }

    /// Permission rules, then the person's approval where the call needs one. False when the call
    /// was refused; the refusal is already in the transcript.
    func passesGates(
        callId: String, toolName: String, argsJson: String, callInfo: inout ToolCallInfo
    ) async -> Bool {
        // A standing deny rule ends the call before anyone is asked about it.
        if let verdict = PermissionRules.verdict(
            toolName: toolName, argumentsJson: argsJson, workspaceRoot: workspace.folderPath
        ), verdict.action == .deny {
            callInfo.status = .error
            callInfo.errorMessage = "Denied by a permission rule."
            AuditLog.shared.toolCall(sessionId: session.id, tool: toolName, argumentsJson: argsJson,
                                     decision: .deniedByRule, success: false, note: verdict.explanation)
            accumulator.addToolCall(callInfo)
            workingMessages.append(ChatMessage(
                id: callId, sessionId: session.id, role: .tool,
                content: "Blocked: \(verdict.explanation) Do not retry this call; choose another approach or say what you could not do."
            ))
            return false
        }

        // The person's own rules, read by a local model, get a say before a shell command runs.
        if !loadedSettings.commandReviewerModel.isEmpty,
           let command = CommandReviewer.shellCommand(toolName: toolName, argumentsJson: argsJson),
           case .block(let reason) = await CommandReviewer.review(
                command: command, workspaceRoot: workspace.folderPath, sessionId: session.id,
                setting: loadedSettings.commandReviewerModel,
                providers: PersistenceManager.shared.loadProviders()
           ) {
            callInfo.status = .error
            callInfo.errorMessage = "Blocked by the command reviewer."
            AuditLog.shared.toolCall(sessionId: session.id, tool: toolName, argumentsJson: argsJson,
                                     decision: .deniedByRule, success: false, note: "command reviewer: \(reason)")
            accumulator.addToolCall(callInfo)
            workingMessages.append(ChatMessage(
                id: callId, sessionId: session.id, role: .tool,
                content: "Blocked by the command reviewer: \(reason). Do not retry this command; choose another approach or say what you could not do."
            ))
            return false
        }

        // Sensitive actions (deleting a file, or shell commands under an "always ask"
        // safety policy) are paused for a real user decision before they touch disk.
        if let reason = AgentRunner.approvalReason(
            toolName: toolName,
            argumentsJson: argsJson,
            settings: loadedSettings,
            sessionId: session.id,
            workspaceRoot: workspace.folderPath
        ) {
            if ToolApprovalManager.shared.isUnattended,
               PermissionRules.unattendedAllows(toolName: toolName, argumentsJson: argsJson, workspaceRoot: workspace.folderPath) {
                AuditLog.shared.toolCall(sessionId: session.id, tool: toolName, argumentsJson: argsJson,
                                         decision: .approved, success: true, note: "unattended allow rule: \(reason)")
                // The executor refuses a shell command under "Always Ask" unless an approval is on record.
                ApprovedCalls.record(callId)
                return true
            }
            callInfo.status = .waitingApproval
            callInfo.approvalReason = reason
            accumulator.addToolCall(callInfo)

            let outcome = await ToolApprovalManager.shared.requestApproval(
                callId: callId,
                toolName: toolName,
                argumentsJson: argsJson,
                reason: reason
            )

            if outcome != .approved {
                AuditLog.shared.toolCall(
                    sessionId: session.id, tool: toolName, argumentsJson: argsJson,
                    decision: outcome == .refusedUnattended ? .refusedUnattended : .rejected,
                    success: false, note: reason
                )
                // A person saying no and nobody being there to ask are different events.
                // Reporting the second as the first would tell the model the user made a
                // decision they never made.
                let explanation = outcome == .refusedUnattended
                    ? "This run is unattended, so no one can approve \(reason). Do not retry it; finish what you can without this action and state plainly that it was skipped and why."
                    : "Action rejected by the user (\(reason)). Do not retry this exact call; explain the situation or propose an alternative."
                callInfo.status = .error
                callInfo.errorMessage = outcome == .refusedUnattended
                    ? "Skipped: needs approval, and this run is unattended."
                    : "Blocked: the user did not approve this action."
                accumulator.updateToolCall(callInfo)
                let toolMsg = ChatMessage(
                    id: callId,
                    sessionId: session.id,
                    role: .tool,
                    content: explanation
                )
                workingMessages.append(toolMsg)
                return false
            }

            AgentRunner.rememberApprovedFetch(toolName: toolName, argumentsJson: argsJson, sessionId: session.id)
            callInfo.status = .running
            accumulator.updateToolCall(callInfo)
        } else {
            // An upsert: a sub-agent started early already has its card.
            accumulator.updateToolCall(callInfo)
        }
        return true
    }

    /// Counts identical calls. Returns the warning to attach to the result ("" when there is
    /// none), or nil when the call was repeated so often that the turn is halted.
    func repeatNudge(toolName: String, argsJson: String) -> String? {
        let signature = AgentRunner.callSignature(toolName, argsJson)
        let repeatCount = (identicalToolCounts[signature] ?? 0) + 1
        identicalToolCounts[signature] = repeatCount

        if repeatCount >= 6 {
            accumulator.setHalt(
                reason: "stuck_breaker",
                text: "Identical tool call repeated 6 times (\(toolName)). Press Continue to resume with a new approach."
            )
            halted = true
            return nil
        }

        var stuckNudge = ""
        if repeatCount >= 8 {
            stuckNudge = "\n\n[Stuck breaker] Identical call repeated \(repeatCount) times. Stop looping; change strategy or finish."
        } else if repeatCount >= 5 {
            stuckNudge = "\n\n[Stuck breaker] You've repeated this identical tool call \(repeatCount) times. Try a different approach."
        } else if repeatCount >= 3 {
            stuckNudge = "\n\n[Stuck breaker] Identical tool+args seen \(repeatCount) times — avoid repeating without progress."
        }
        return stuckNudge
    }

    /// Run the call, or refuse it and say why: plan mode, a tool that is off, an unchanged file
    /// already read, a call that has already failed the same way.
    func execute(
        callId: String,
        toolName: String,
        argsJson: inout String,
        callInfo: inout ToolCallInfo,
        prefetched: inout [String: Task<ToolExecutionResult, Never>]
    ) async -> CallOutcome {
        var resultOutput: String
        var resultSuccess = true
        var resultError: String?
        var producedImages: [String] = []

        if toolName == "request_secret" {
            let args = (argsJson.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
            let name = (args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let reason = (args["reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !AgentSecrets.isValidName(name) {
                resultSuccess = false
                resultError = "invalid name"
                resultOutput = "Error: name must be an environment variable name: upper-case letters, digits and underscores, starting with a letter (for example GITHUB_TOKEN)."
            } else if AgentSecrets.has(name) {
                resultOutput = "\(name) is already saved. Shell commands can use $\(name). Ask again only if it was rejected as wrong."
            } else if ToolApprovalManager.shared.isUnattended {
                resultSuccess = false
                resultError = "no one is available to enter it"
                resultOutput = "Error: this run is unattended, so nobody can enter a secret. Do not ask again: say that \(name) is needed and stop."
            } else {
                switch await SecretRequestManager.shared.request(name: name, reason: reason, callId: callId) {
                case .saved:
                    resultOutput = "Saved. Shell commands can use it as $\(name); you cannot read the value and any output that contains it is redacted."
                case .declined:
                    resultSuccess = false
                    resultError = "declined"
                    resultOutput = "The user declined to provide \(name). Do not ask again; continue without it or say what you cannot do."
                case .failed:
                    resultSuccess = false
                    resultError = "could not save"
                    resultOutput = "Error: \(name) could not be saved to the Keychain."
                }
            }
        } else if toolName == "ask_user" {
            askUserStreak += 1
            if askUserStreak > 5 {
                resultSuccess = false
                resultError = "ask_user streak capped at 5. Stop asking and proceed with best judgment or finish."
                resultOutput = resultError!
            } else if ToolApprovalManager.shared.isUnattended {
                // A run started from a schedule, Shortcut or Loop has no one to answer.
                // Waiting would hold the run — and the scheduler behind it — forever.
                resultSuccess = false
                resultError = "no one is available to answer"
                resultOutput = "Error: this run is unattended, so nobody can answer questions. Do not ask again: choose the most reasonable option yourself, say which you chose, and continue."
            } else {
                let parsed = AgentRunner.parseAskUserArgs(argsJson)
                let answer = await UserChoiceManager.shared.request(
                    question: parsed.question,
                    options: parsed.options,
                    callId: callId
                )
                resultOutput = answer
            }
        } else {
            askUserStreak = 0

            if toolName == "exit_plan_mode" {
                await exitPlanMode()
                resultOutput = "Plan mode exited."
            } else if planModeActive, ToolCallRepair.isBlockedInPlanMode(toolName) {
                // The tool list is filtered in plan mode, but a model can still name a tool
                // it was not offered — and the dispatcher resolves aliases such as `bash`
                // and `write`. Enforce it here, where the call would actually run.
                resultSuccess = false
                resultError = "blocked in plan mode"
                resultOutput = "Error: plan mode is on, so `\(toolName)` (it changes files or runs commands) was not run. Propose your plan, then call `exit_plan_mode` once the user approves."
                accumulator.appendNotice("Blocked `\(toolName)` in plan mode.")
            } else if planModeActive, await AgentRunner.planModeRefusesMCP(
                toolName: toolName, argumentsJson: argsJson, settings: loadedSettings
            ) {
                // The tool list hides MCP writes in plan mode, but a model can still name
                // one, and the approval prompt that would catch it is gone under
                // "Allow Everything". Anything not positively a read is refused here.
                resultSuccess = false
                resultError = "blocked in plan mode"
                resultOutput = "Error: plan mode is on, so `\(toolName)` (an MCP tool that may change data) was not run. Propose your plan, then call `exit_plan_mode` once the user approves."
                accumulator.appendNotice("Blocked `\(toolName)` in plan mode.")
            } else if MCPNamespacedTool.isNamespaced(toolName),
                      !SubAgentExecutor.agentAllowsMCP(toolId: toolName, toolName: toolName, agent: agent, settings: loadedSettings) {
                resultSuccess = false
                resultError = "tool is not enabled for this agent"
                resultOutput = "Error: `\(toolName)` is not enabled for this agent, so it was not run. Use another tool, or tell the user it is unavailable."
                accumulator.appendNotice("Blocked `\(toolName)`: not enabled for this agent.")
            } else if !MCPNamespacedTool.isNamespaced(toolName),
                      disabledToolNames.contains(AgentRunner.canonicalToolName(toolName)) {
                resultSuccess = false
                resultError = "tool is switched off"
                resultOutput = "Error: `\(toolName)` is switched off in Settings → Tools, so it was not run. Use another tool, or tell the user it is unavailable."
                accumulator.appendNotice("Blocked `\(toolName)`: switched off in Settings.")
            } else if let note = AgentRunner.unchangedReadNote(
                toolName: toolName, argumentsJson: argsJson, workspaceRoot: workspace.folderPath,
                log: readLog, transcript: workingMessages
            ) {
                resultOutput = note
                accumulator.appendNotice("Skipped re-reading an unchanged file.")
            } else if let missing = AgentRunner.missingPathKey(toolName, argsJson, workspaceRoot: workspace.folderPath),
                      let prior = missingPathFailures[missing],
                      prior.count >= AgentRunner.identicalFailureLimit {
                // The same nonexistent path with a different offset or limit is not a new
                // attempt. Observed: twelve `file_read` calls on one misspelled path, each
                // varying `offset`, so the identical-call check never matched — while the
                // error text named the right file every time.
                resultSuccess = false
                resultError = "repeated identical call"
                resultOutput = """
                Error: that path does not exist, and it has already failed \(prior.count) times \
                this turn (changing offset or limit does not help). It was not run again.

                \(prior.hint)

                Use the corrected path from the hint above, or `glob` to find the file.
                """
                accumulator.appendNotice("Blocked a repeated call on a missing path (\(toolName)).")
            } else if let priorFailures = repeatedFailures[AgentRunner.callSignature(toolName, argsJson)],
                      priorFailures >= AgentRunner.identicalFailureLimit {
                // Refuse to run a call that has already failed identically.
                //
                // Dead-end detection existed only for MCP (`mcpDeadEnds`), so a
                // first-party tool could fail the same way forever. Observed: a model
                // called `screenshot_window` with identical arguments eight times and was
                // still going when the user stopped it by hand. The model is not being
                // stupid — nothing told it the attempt was hopeless, and "try again" is a
                // reasonable thing to do once.
                resultSuccess = false
                resultError = "repeated identical call"
                resultOutput = """
                Error: this exact call — `\(toolName)` with these exact arguments — has \
                already failed \(priorFailures) times this turn, with the same result each \
                time. It was not run again.

                Nothing has changed that would make it succeed. Either change the \
                arguments, use a different tool, or tell the user what is blocking you and \
                stop. Do not call it again unchanged.
                """
                accumulator.appendNotice("Blocked a repeated failing call to \(toolName).")
            } else {
                let ran = await perform(
                    callId: callId, toolName: toolName, argsJson: &argsJson, callInfo: &callInfo, prefetched: &prefetched
                )
                resultSuccess = ran.success
                resultOutput = ran.output
                resultError = ran.error
                producedImages = ran.producedImages
            }
        }
        return CallOutcome(output: resultOutput, success: resultSuccess, error: resultError, producedImages: producedImages)
    }

    /// Leave plan mode and give the agent back the tools it hid.
    func exitPlanMode() async {
        planModeActive = false
        var settings = PersistenceManager.shared.loadSettings()
        settings.planModeEnabled = false
        PersistenceManager.shared.saveSettings(settings)
        availableTools = PersistenceManager.shared.loadTools().filter(\.isEnabled)
        _ = ToolSchemaCatalog.ensureParityTools(in: &availableTools)
        appendComputerTools()
        for t in mcpTools {
            if !availableTools.contains(where: { $0.id == t.id || $0.name == t.name }) {
                availableTools.append(t)
            }
        }
        // Tools promoted from a meta-tool catalog earlier this turn are still
        // callable; the reload above dropped them from the list.
        for promoted in await MCPPromotedToolRegistry.shared.all(owner: session.id) {
            let server = loadedSettings.mcpServers.first { $0.id == promoted.serverId }
            let effect = MCPEffectCatalog.classifyNested(server: server, nestedToolName: promoted.injectName)
            let model = MCPCatalogPromote.toolModel(for: promoted, effect: effect)
            if !availableTools.contains(where: { $0.name == model.name }) {
                availableTools.append(model)
            }
        }
        // The reload also brought back the agent tools this agent was not offered.
        availableTools.removeAll { tool in
            (tool.name == "agent_spawn" && !canDelegate)
                || (tool.name == "agent_message" && !agent.canCommunicateWithOthers)
        }
        accumulator.appendNotice("Plan mode exited.")
        if let host = EngineHosting.host {
            var liveSettings = host.settings
            liveSettings.planModeEnabled = false
            host.settings = liveSettings
            host.showToast("Plan mode exited")
        }
    }

    /// Hand the call to the tool engine and pass on what it created: messages, sub-agent tasks, todos.
    func perform(
        callId: String,
        toolName: String,
        argsJson: inout String,
        callInfo: inout ToolCallInfo,
        prefetched: inout [String: Task<ToolExecutionResult, Never>]
    ) async -> CallOutcome {
        var resultSuccess: Bool
        var resultOutput: String
        var resultError: String?
        var producedImages: [String]
        let runFrame = AgentRunContext.Frame(
            provider: provider, model: model, depth: 0, sessionId: session.id,
            reasoningEffort: effectiveReasoningEffort,
            scope: ToolExecutionScope(tools: availableTools)
        )
        let result: ToolExecutionResult
        if let early = prefetched.removeValue(forKey: callId) {
            // The early call runs in its own task, so Stop has to be passed on:
            // a sub-agent started early would otherwise run to its deadline.
            result = await withTaskCancellationHandler {
                await early.value
            } onCancel: {
                early.cancel()
            }
        } else {
            result = await AgentRunContext.$current.withValue(runFrame) {
                await ToolExecutionEngine.shared.execute(
                    toolName: toolName,
                    argumentsJson: argsJson,
                    workspace: workspace,
                    currentAgent: agent,
                    callId: callInfo.id
                )
            }
        }
        resultSuccess = result.success
        resultOutput = AgentRunner.describeToolResult(result)
        resultError = result.error
        producedImages = result.producedImages
        callInfo.fileDiff = result.fileDiff
        callInfo.fileDiffs = result.fileDiffs

        // `agent_message` builds an `AgentMessage` and hands it back here.
        // `ToolExecutionResult.createdAgentMessage` had no reader, so every message
        // the agent sent with that tool was reported as sent and shown nowhere.
        if let sent = result.createdAgentMessage {
            onInterAgentMessage(sent)
        }
        // Same class of bug, one field over: `agent_spawn` returned the task it ran
        // and nothing read it, so a real delegation never reached the Sub-Agent
        // Tree, the message's task cards or the Agent Messages log.
        if let task = result.createdSubAgentTask {
            accumulator.upsertSubAgentTask(task)
            onSubAgentTaskCreated(task)
            onSubAgentTaskUpdated(task)
            onInterAgentMessage(AgentMessage(
                fromAgentId: task.parentAgentId,
                fromAgentName: task.parentAgentName,
                toAgentId: task.subAgentId,
                toAgentName: task.subAgentName,
                messageType: .taskDelegation,
                content: task.taskTitle
            ))
            onInterAgentMessage(AgentMessage(
                fromAgentId: task.subAgentId,
                fromAgentName: task.subAgentName,
                toAgentId: task.parentAgentId,
                toAgentName: task.parentAgentName,
                messageType: .taskResponse,
                content: task.resultSummary
            ))
        }
        if let todos = result.sessionTodos {
            onSessionTodosUpdated?(todos)
        }

        // Dispatcher servers reject `"arguments":"{}"` (a string). Retry once with
        // a real map — but only when the nested target is readable. Substituting a
        // different tool would run something the model never asked for.
        if !resultSuccess,
           toolName.lowercased().contains("call_tool_by_name"),
           let nested = AgentRunner.macUseNestedToolName(from: argsJson),
           (resultOutput + (resultError ?? "")).localizedCaseInsensitiveContains("expected a map")
            || (resultOutput + (resultError ?? "")).localizedCaseInsensitiveContains("invalid type: string") {
            let repaired = MCPToolArgumentDefaults.macUseCallArgsJSON(toolName: nested)
            argsJson = repaired
            callInfo.argumentsJson = repaired
            accumulator.updateToolCall(callInfo)
            accumulator.appendNotice("Retrying `\(nested)` with object `arguments`…")
            let retry = await AgentRunContext.$current.withValue(runFrame) {
                await ToolExecutionEngine.shared.execute(
                    toolName: toolName,
                    argumentsJson: repaired,
                    workspace: workspace,
                    currentAgent: agent,
                    callId: callInfo.id
                )
            }
            resultSuccess = retry.success
            resultOutput = AgentRunner.describeToolResult(retry)
            resultError = retry.error
            producedImages = retry.producedImages
            callInfo.fileDiff = retry.fileDiff
            callInfo.fileDiffs = retry.fileDiffs
        }
        return CallOutcome(output: resultOutput, success: resultSuccess, error: resultError, producedImages: producedImages)
    }

    /// Bookkeeping for the repeat breakers: what was read, and which calls keep failing.
    func noteReadsAndFailures(callId: String, toolName: String, argsJson: String, outcome: CallOutcome) {
        let resultOutput = outcome.output
        let resultSuccess = outcome.success
        let resultError = outcome.error
        // Remember real reads only; a skipped one points back at the read it stands for.
        if resultSuccess, AgentRunner.canonicalToolName(toolName) == "file_read",
           !resultOutput.hasPrefix("Unchanged since"),
           let path = AgentRunner.readTarget(argumentsJson: argsJson, workspaceRoot: workspace.folderPath) {
            readLog[AgentRunner.callSignature(toolName, argsJson)] = AgentRunner.RecordedRead(
                callId: callId, modified: AgentRunner.modificationDate(path), step: iteration
            )
        }

        // A change to the files ends the sameness. `build_project {}` after an edit is not
        // the same call as `build_project {}` before it, and counting them together halted a
        // fix-build-fix turn at the twelfth build. Only real edits reset the counts; a
        // repeated shell command changes nothing the model can rely on.
        if resultSuccess, AgentRunner.changesFiles(toolName) {
            identicalToolCounts.removeAll()
            repeatedFailures.removeAll()
            missingPathFailures.removeAll()
        }

        // Track identical failures so the branch above can refuse the third one.
        let repeatKey = AgentRunner.callSignature(toolName, argsJson)
        if resultSuccess {
            repeatedFailures[repeatKey] = 0
        } else if resultError != "repeated identical call" {
            repeatedFailures[repeatKey, default: 0] += 1
            if let missing = AgentRunner.missingPathKey(toolName, argsJson, workspaceRoot: workspace.folderPath),
               AgentRunner.isMissingPathFailure(resultOutput + " " + (resultError ?? "")) {
                let hint = AgentRunner.didYouMeanHint(in: resultOutput + " " + (resultError ?? ""))
                missingPathFailures[missing] = ((missingPathFailures[missing]?.count ?? 0) + 1, hint)
            }
        }
    }

    /// A call that got nowhere: it failed, or a search came back empty.
    nonisolated static func isUnproductive(toolName: String, success: Bool, output: String) -> Bool {
        if !success { return true }
        let name = AgentRunner.canonicalToolName(toolName)
        guard ["glob", "grep", "find_symbol", "workspace_semantic_search", "find_references"].contains(name) else {
            return false
        }
        let head = output.prefix(200).lowercased()
        return head.contains("no files match") || head.contains("no matches") || head.contains("0 results")
            || head.contains("not found")
    }

    /// Ends the turn after a run of calls that all got nowhere. Any call that returns something,
    /// or an edit, resets it. The person is told why and can press Continue to try another way.
    func trackUnproductiveStreak(toolName: String, outcome: CallOutcome) {
        let productive = !Self.isUnproductive(toolName: toolName, success: outcome.success, output: outcome.output)
        if productive || AgentRunner.changesFiles(toolName) {
            unproductiveStreak = 0
            return
        }
        unproductiveStreak += 1
        if unproductiveStreak >= Self.unproductiveHaltAt {
            accumulator.setHalt(
                reason: "stuck_breaker",
                text: "The last \(unproductiveStreak) tool calls all failed or found nothing, so this turn was stopped to avoid spending more on a dead end. Tell me what to try, or press Continue."
            )
            halted = true
        }
    }

    /// Milestones (the cheap moment to compact) and MCP calls that retrying will not fix.
    func noteProgress(toolName: String, outcome: CallOutcome) {
        let resultOutput = outcome.output
        let resultSuccess = outcome.success
        let resultError = outcome.error
        if ContextCompactor.isMilestone(
            toolName: toolName,
            succeeded: resultSuccess,
            output: resultOutput
        ) {
            reachedMilestoneThisIteration = true
        }

        trackUnproductiveStreak(toolName: toolName, outcome: outcome)

        // Track MCP failures that repeating will not fix. A model that keeps re-sending a
        // broken call burns the whole step budget without noticing.
        let isMCPCall = MCPNamespacedTool.isNamespaced(toolName)
            || toolName == "mcp_call"
            || toolName == "call_mcp_tool"
        if isMCPCall {
            let combined = resultOutput + (resultError ?? "")
            if MCPFailureClassifier.isDeadEnd(combined) {
                mcpDeadEnds += 1
            } else {
                mcpDeadEnds = 0
            }
        }
    }

    /// Tools the call asked to load, or a catalog it returned: callable from the next step.
    func offerToolsTheCallUnlocked(
        toolName: String, argsJson: String, outcome: CallOutcome, notesAfterResults: inout [ChatMessage]
    ) async {
        let resultOutput = outcome.output
        let resultSuccess = outcome.success
        // Schemas the model asked for: from the next step they are real tools, so it calls
        // them with typed arguments instead of describing them again.
        if resultSuccess, AgentRunner.canonicalToolName(toolName) == "mcp_describe",
           let data = argsJson.data(using: .utf8),
           let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let query = args["query"] as? String ?? args["name"] as? String ?? args["tool"] as? String ?? ""
            let limit = (args["limit"] as? Int) ?? Int(args["limit"] as? String ?? "") ?? MCPToolSearch.defaultLimit
            for tool in MCPToolSearch.match(query: query, in: mcpTools, limit: limit)
            where !availableTools.contains(where: { $0.id == tool.id || $0.name == tool.name })
                && !(planModeActive && tool.requiresApproval) {
                availableTools.append(tool)
            }
        }

        // Same for built-in tools the model asked `tool_describe` to load.
        if resultSuccess, AgentRunner.canonicalToolName(toolName) == "tool_describe",
           let data = argsJson.data(using: .utf8),
           let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let query = args["query"] as? String ?? args["name"] as? String ?? args["tool"] as? String ?? ""
            let limit = (args["limit"] as? Int) ?? Int(args["limit"] as? String ?? "") ?? MCPToolSearch.defaultLimit
            for tool in MCPToolSearch.match(query: query, in: deferredBuiltIns, limit: limit)
            where !availableTools.contains(where: { $0.id == tool.id || $0.name == tool.name })
                && !(planModeActive && ToolCallRepair.isBlockedInPlanMode(tool.name)) {
                availableTools.append(tool)
                BuiltInToolSearch.LoadedInChat.shared.record([tool.name], for: session.id)
            }
        }

        // A meta-tool catalog came back: promote its entries to directly callable tools so
        // the next step is one hop instead of a hand-nested dispatcher call.
        if resultSuccess,
           MCPCatalogPromote.isCatalogSource(toolName),
           let parsed = MCPNamespacedTool.parse(toolName),
           let server = loadedSettings.mcpServers.first(where: { $0.id == parsed.serverId }) {
            let dispatcher = AgentRunner.dispatcherToolName(
                for: server,
                among: availableTools,
                fallbackLeaf: parsed.toolName
            )
            let harvested = MCPCatalogPromote.harvest(
                server: server,
                executeTool: dispatcher,
                // Raw, not bounded: the bounded copy is head+tail and no longer parses.
                resultText: resultOutput
            ).filter { MCPToolGate.isToolEnabled(server: server, toolName: $0.injectName) }

            let newcomers = await MCPPromotedToolRegistry.shared.register(harvested, owner: session.id)
            if !newcomers.isEmpty {
                for promoted in newcomers {
                    let effect = MCPEffectCatalog.classifyNested(
                        server: server,
                        nestedToolName: promoted.injectName
                    )
                    let model = MCPCatalogPromote.toolModel(for: promoted, effect: effect)
                    if !availableTools.contains(where: { $0.name == model.name }) {
                        availableTools.append(model)
                    }
                }
                let names = newcomers.prefix(8).map(\.chatName).joined(separator: ", ")
                let more = newcomers.count > 8 ? " (+\(newcomers.count - 8) more)" : ""
                accumulator.appendNotice("Promoted \(newcomers.count) \(server.name) tools to direct calls.")
                notesAfterResults.append(
                    ChatMessage(
                        sessionId: session.id,
                        role: .user,
                        content: """
                        \(newcomers.count) tools on \(server.name) are now directly callable \
                        this turn: \(names)\(more). Call them by exactly those \
                        names, with each tool's own arguments — \
                        do not wrap them in \(dispatcher) again.
                        """
                    )
                )
            }
        }
    }

    /// At the round cap: carry on for another allowance when the last step still got somewhere
    /// (a call succeeded, MCP is not stuck) and no budget has stopped the turn. The token and
    /// cost limits keep applying, so this cannot run away; it only spares the person pressing
    /// Continue on a turn that was working.
    func extendRoundLimitIfProgressing() -> Bool {
        guard iteration >= roundLimit, !halted, !finishedNaturally,
              roundExtensions < Self.maxRoundExtensions,
              succeededCallsThisStep > 0, mcpDeadEnds < 3 else { return false }
        roundExtensions += 1
        roundLimit += maxIterations
        accumulator.appendNotice(
            "Reached \(iteration) rounds and still making progress; continuing "
                + "(extension \(roundExtensions) of \(Self.maxRoundExtensions))."
        )
        return true
    }

    /// Ask the Hindsight memory server what it knows about this request, before the model starts.
    /// The model was left to call `recall` itself, and one that starts from nothing does not know
    /// there is anything to recall. Skipped unless the server is on and this agent may use recall;
    /// and bounded by a timeout, since memory must never be the reason a turn is slow.
    func recallFromHindsight() async -> String? {
        let recallTool = AgentRoleProfiles.hindsightTool("recall")
        guard let server = loadedSettings.mcpServers.first(where: { $0.id == AgentRoleProfiles.hindsightServerId && $0.isEnabled }),
              SubAgentExecutor.agentAllowsMCP(toolId: recallTool, toolName: recallTool, agent: agent, settings: loadedSettings),
              let query = MemoryPrompt.recallQuery(prompt: lastPrompt, previousUserMessages: session.messages.filter { $0.role == .user }.map(\.content))
        else { return nil }
        let workspace = self.workspace
        let output: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                await MCPClientManager.shared.dispatchToolCall(
                    serverConfig: server, serverIdentifier: server.name, toolName: "recall",
                    arguments: ["query": query, "max_tokens": 1200, "budget": "low"], workspace: workspace
                )
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(MemoryPrompt.recallTimeoutSeconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return output.flatMap(MemoryPrompt.usableRecall)
    }

    /// After three steps in a row that each made a single read-only call (and again at nine), tell the model
    /// to issue independent reads together. Smaller models rarely batch on their own, and a
    /// 50-round turn can turn out to be 30 rounds of one `grep` or `file_read` each.
    func batchingNudge(for calls: [PendingCall]) -> ChatMessage? {
        guard calls.count == 1, AgentRunner.isParallelSafe(calls[0].tool) else {
            soloReadSteps = 0
            return nil
        }
        soloReadSteps += 1
        // Early, and once more if it carries on: a weaker model ignores the first reminder.
        guard soloReadSteps == 3 || soloReadSteps == 9 else { return nil }
        return ChatMessage(
            sessionId: session.id,
            role: .user,
            content: """
            [System]: Your last \(soloReadSteps) steps each made one read-only call. Every step \
            re-sends the whole conversation and counts toward this turn's round cap. When you \
            need several files or searches, issue them all in ONE response, and read the region \
            you need in one call rather than in small slices.
            """
        )
    }

    /// After every result is in: notes held back, mail from other agents, MCP escalation.
    func finishToolRound(_ notesAfterResults: [ChatMessage]) {
        workingMessages.append(contentsOf: notesAfterResults)

        // What other agents sent this turn with `agent_message`, after the results so the
        // call/result pairing is intact.
        let letters = AgentMailbox.shared.drain(mailboxId)
        if !letters.isEmpty {
            workingMessages.append(ChatMessage(
                sessionId: session.id,
                role: .user,
                content: AgentMailbox.note(for: letters)
            ))
            accumulator.appendNotice("\(letters.count) message\(letters.count == 1 ? "" : "s") from other agents.")
        }

        // MCP escalation. Repeating a call that cannot succeed is the most common way a turn
        // burns its whole step budget, so warn once, then take the tools away.
        if !warnedMcpStall, mcpDeadEnds >= 3 {
            warnedMcpStall = true
            workingMessages.append(ChatMessage(
                sessionId: session.id,
                role: .user,
                content: """
                [System]: MCP calls have failed \(mcpDeadEnds) times in a row. Stop retrying the \
                same call. Fix the arguments using the recovery hint in the last tool result, \
                use a different enabled server, use a built-in tool, or answer from what you \
                already have.
                """
            ))
        }
        if !mcpDisabledThisTurn, mcpDeadEnds >= 5 {
            mcpDisabledThisTurn = true
            availableTools.removeAll { tool in
                MCPNamespacedTool.isNamespaced(tool.name)
                    || tool.name == "mcp_call"
                    || tool.name == "call_mcp_tool"
            }
            accumulator.appendNotice("MCP tools disabled for this turn after \(mcpDeadEnds) failures.")
            workingMessages.append(ChatMessage(
                sessionId: session.id,
                role: .user,
                content: """
                [System]: MCP tools are disabled for the rest of this turn after \(mcpDeadEnds) \
                consecutive failures. Do not attempt another MCP call. Finish with built-in \
                tools or tell the user plainly which MCP server failed and what it reported.
                """
            ))
        }

        // Do not dump raw tool JSON/text into the user-facing chat bubble.
        // The tool observations are already fed back to the LLM in workingMessages as role: .tool / user observation,
        // allowing the LLM to read the result and write a clean, user-friendly natural language response.
    }
}
