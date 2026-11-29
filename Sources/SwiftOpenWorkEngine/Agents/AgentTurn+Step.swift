import Foundation
import SwiftOpenWorkCore
import SwiftOpenWorkStorage

@MainActor
extension AgentTurn {
    // MARK: - One step

    /// One model reply and whatever it asked for.
    func runStep() async -> StepOutcome {
        if Task.isCancelled {
            accumulator.setHalt(reason: "stopped", text: "Generation stopped.")
            halted = true
            return .endTurn
        }

        iteration += 1
        await ModHost.shared.turnStep(turnId: session.id, index: iteration, model: model.id, messageCount: workingMessages.count)

        await compactContext()
        guard let step = await streamStep() else { return .endTurn }
        if endsAfterStream(step) { return .endTurn }
        if recordUsageAndCheckBudgets(step) { return .endTurn }

        // Inventory questions should be one-shot answers — never enter a tool loop.
        if inventoryPrompt || groupToolless {
            finalStepText = accumulator.stepText(from: step.turnTextBefore.count)
            finishedNaturally = true
            return .endTurn
        }

        let pendingCallsToExecute = await collectToolCalls(step)
        if pendingCallsToExecute.isEmpty {
            return await answerOrNudge(step)
        }
        return await runToolCalls(step, pendingCallsToExecute)
    }

    /// Fold and compact the transcript when the context is under pressure or a milestone passed.
    func compactContext() async {
        // Only under real context pressure: every fold rewrites history, and a local model's
        // KV cache cannot continue through a rewrite, so each one is a full re-read. See
        // `ContextCompactor.foldOldToolResults`.
        workingMessages = ContextCompactor.foldOldToolResults(
            workingMessages,
            pressure: (
                estimatedTokens: ContextCompactor.estimatedTokens(
                    workingMessages, extraCharacters: systemPromptWithTools.count
                ),
                windowTokens: model.contextWindow
            )
        )

        // A milestone reached this iteration — a green build or test run, a clean tree — means
        // the work behind it is settled. Compacting here trades detail for room at the
        // cheapest possible moment, instead of waiting for the token budget to force it at a
        // worse one, mid-task.
        //
        // It does cost one KV cache rebuild: rewriting history is exactly what
        // `MLXSessionReuse` refuses to continue through, and correctly so. The rebuild is over
        // the *compacted* prefix, though, so it is cheaper than the prefill that would have
        // been paid on the uncompacted one — and it happens at a milestone rather than
        // mid-task.
        if loadedSettings.autoCompactContext, reachedMilestoneThisIteration {
            let tokensBefore = ContextCompactor.estimatedTokens(workingMessages)
            let compacted = ContextCompactor.compactAtMilestone(
                workingMessages, currentRequestId: currentRequestId, pinnedFacts: session.pinnedFacts
            )
            workingMessages = compacted.messages
            if compacted.didCompact {
                ContextSavings.shared.recordTokens(
                    sessionId: session.id,
                    savedTokens: tokensBefore - ContextCompactor.estimatedTokens(workingMessages)
                )
                accumulator.appendNotice("Milestone reached — earlier steps compacted.")
            }
        }
        reachedMilestoneThisIteration = false

        if loadedSettings.autoCompactContext {
            let threshold = ContextCompactor.compactionThreshold(
                settingTokens: loadedSettings.contextCompactionThresholdTokens,
                contextWindow: model.contextWindow
            )
            // A local model's account of what is about to be dropped, when the person chose
            // one. Asked only when compaction will actually happen.
            var droppedSummary: String?
            if !loadedSettings.compactionSummarizerModel.isEmpty,
               let dropped = ContextCompactor.messagesToDrop(
                workingMessages, thresholdTokens: threshold,
                currentRequestId: currentRequestId, extraCharacters: systemPromptWithTools.count
               ) {
                droppedSummary = await CompactionSummarizer.summarize(
                    dropped,
                    setting: loadedSettings.compactionSummarizerModel,
                    providers: PersistenceManager.shared.loadProviders()
                )
            }
            let tokensBefore = ContextCompactor.estimatedTokens(workingMessages)
            let compacted = ContextCompactor.compactIfNeeded(
                workingMessages,
                thresholdTokens: threshold,
                currentRequestId: currentRequestId,
                extraCharacters: systemPromptWithTools.count,
                pinnedFacts: session.pinnedFacts,
                summary: droppedSummary
            )
            workingMessages = compacted.messages
            if compacted.didCompact {
                ContextSavings.shared.recordTokens(
                    sessionId: session.id,
                    savedTokens: tokensBefore - ContextCompactor.estimatedTokens(workingMessages)
                )
                accumulator.appendNotice(droppedSummary == nil
                    ? "Context compacted to free tokens."
                    : "Context compacted to free tokens; a local model summarised the dropped steps.")
            }
        }
    }

    /// Send the request and apply the reply as it streams. Nil when the provider failed.
    func streamStep() async -> StreamedStep? {
        // The tasks below outlive this call's stack frame, so they take values, not `self`.
        let accumulator = self.accumulator
        let provider = self.provider
        let model = self.model
        let agent = self.agent
        let systemPromptWithTools = self.systemPromptWithTools
        let effectiveReasoningEffort = self.effectiveReasoningEffort
        let availableTools = self.availableTools

        // Track newly emitted native tool calls during this single turn.
        // Use a lock-backed collector: onChunk runs off the MainActor, and the previous
        // `Task { @MainActor in nativeEmittedToolCalls.append }` raced so tool calls were
        // often lost — the model looked "stuck" narrating without ever executing.
        let toolCallCollector = AgentToolCallCollector()
        let thinkingCollector = AgentThinkingBlockCollector()
        accumulator.beginIteration()
        let textBridge = AgentStreamTextBridge()
        let turnTextBefore = accumulator.fullText
        let stopper = AgentStreamStopper()
        let breakLoops = loadedSettings.autoLoopBreakerEnabled
        // The check is not free, and running it on every token made its cost grow with the
        // answer. Every pattern it looks for needs dozens of tokens to form, so sampling the
        // tail periodically catches the same loops far earlier than waiting for the stream to
        // end, which is what used to happen.
        let checkEvery = 24
        let sinceLastCheck = StreamTickCounter()

        // Snapshot before the Task exists. Passing `workingMessages` directly would capture
        // the mutable local rather than evaluating it at the call site, and the loop appends
        // to it further down — safe only because the stream is awaited first, which the
        // compiler cannot see and a later edit could quietly break.
        let messagesForRequest = workingMessages

        // One consumer applies the chunks in the order they arrived. A task per chunk made no
        // such promise, so the UI could apply token 12 before token 11 (the reconcile below
        // repaired a wrong length, not a wrong order).
        let (chunkStream, chunkContinuation) = AsyncStream.makeStream(of: LLMStreamChunk.self)
        let chunkConsumer = Task { @MainActor in
            for await chunk in chunkStream { accumulator.applyChunk(chunk) }
        }

        do {
            let streamTask = Task<Void, Error> {
                try await ProviderRouter.shared.stream(
                    provider: provider,
                    model: model,
                    systemPrompt: systemPromptWithTools,
                    messages: messagesForRequest,
                    temperature: agent.temperature,
                    maxTokens: agent.maxTokens,
                    reasoningEffort: effectiveReasoningEffort,
                    tools: availableTools
                ) { chunk in
                    for tc in chunk.toolCalls {
                        toolCallCollector.add(tc)
                    }
                    for block in chunk.thinkingBlocks {
                        thinkingCollector.add(block)
                    }
                    textBridge.ingest(chunk)
                    let grewText = !chunk.deltaText.isEmpty
                    let grewReasoning = !(chunk.deltaReasoning ?? "").isEmpty
                    if breakLoops, grewText || grewReasoning, sinceLastCheck.tick(every: checkEvery) {
                        if AgentStreamAccumulator.detectsRepetitionLoop(in: textBridge.textTail())
                            || AgentStreamAccumulator.detectsRepetitionLoop(in: textBridge.reasoningTail()) {
                            stopper.stop(reason: "repetition")
                        }
                    }
                    chunkContinuation.yield(chunk)
                }
            }
            stopper.attach(streamTask)
            do {
                // `streamTask` is unstructured, so cancelling this run did not reach it: Stop
                // left the model generating (and billing) until it finished by itself.
                try await withTaskCancellationHandler {
                    try await streamTask.value
                } onCancel: {
                    streamTask.cancel()
                }
            } catch {
                // Cancelling a stream surfaces differently per transport — `CancellationError`
                // in-process, `URLError.cancelled` over HTTP. If we asked for the stop, none of
                // them is a failure, and reporting one would blame the provider for our own
                // decision. Anything else is a real error and rethrows.
                guard stopper.stoppedReason != nil || Task.isCancelled else { throw error }
            }
            chunkContinuation.finish()
            await chunkConsumer.value
        } catch {
            chunkContinuation.finish()
            await chunkConsumer.value
            let snap = textBridge.snapshot()
            accumulator.reconcileFromBridge(
                text: snap.text,
                reasoning: snap.reasoning,
                promptTokens: snap.promptTokens,
                completionTokens: snap.completionTokens
            )
            accumulator.handleError(error)
            return nil
        }

        // Flush / recover MainActor UI updates from stream callbacks
        let snap = textBridge.snapshot()
        accumulator.reconcileFromBridge(
            text: snap.text,
            reasoning: snap.reasoning,
            promptTokens: snap.promptTokens,
            completionTokens: snap.completionTokens
        )
        await Task.yield()

        return StreamedStep(
            turnTextBefore: turnTextBefore,
            messagesForRequest: messagesForRequest,
            snap: snap,
            stopper: stopper,
            toolCallCollector: toolCallCollector,
            thinkingCollector: thinkingCollector
        )
    }

    /// True when the person pressed Stop or the model was cut off for repeating itself.
    func endsAfterStream(_ step: StreamedStep) -> Bool {
        let turnTextBefore = step.turnTextBefore
        let stopper = step.stopper
        // The user pressed Stop while the model was generating. Say so and end the turn; the
        // partial text is kept, and no tool call from a half-finished step is run.
        if Task.isCancelled, stopper.stoppedReason == nil {
            accumulator.setHalt(reason: "stopped", text: "Generation stopped.")
            halted = true
            return true
        }

        if stopper.stoppedReason != nil || accumulator.isLoopDetected {
            // Say so. A silently truncated repetitive answer looks like the model simply
            // stopped, and the user has no way to know the app cut it off or why.
            accumulator.appendNotice("Stopped: the model was repeating itself.")
            // The repeated text was left as the reply, and nothing said what the turn had
            // done or how to go on: a thirty-minute turn ended on its own looping narration.
            // It moves to Reasoning, and the halt offers Continue from the tool results.
            accumulator.hideTurnNarration(beforeLength: turnTextBefore.count)
            let ran = accumulator.message.toolCalls.count
            accumulator.setHalt(
                reason: "repetition",
                text: "The model started repeating itself, so this turn was cut off"
                    + (ran > 0 ? " after \(ran) tool call(s)" : "")
                    + ". Press Continue to resume from where it got to."
            )
            halted = true
            return true
        }
        return false
    }

    /// Add the step's tokens to the turn's totals. True when a token or cost budget ended the turn.
    func recordUsageAndCheckBudgets(_ step: StreamedStep) -> Bool {
        let messagesForRequest = step.messagesForRequest
        let snap = step.snap
        // This step's own usage. The message keeps the last value it was given, so when a
        // provider reported nothing for a step, adding the message's figure counted the
        // previous step again.
        // On a local engine with a prefix cache, each step's reported prompt includes the
        // previous steps' text, which was already in the cache and cost nothing to re-read.
        // Only what the step added counts toward the budget, so it caps real work (new reads,
        // new output) and not the number of rounds times the context size.
        if CompactionSummarizer.isLocal(provider.kind), lastStepPrompt > 0, snap.promptTokens >= lastStepPrompt {
            turnPromptTokens += snap.promptTokens - lastStepPrompt
        } else {
            turnPromptTokens += snap.promptTokens
        }
        if snap.promptTokens > 0 { lastStepPrompt = snap.promptTokens }
        turnCompletionTokens += snap.completionTokens
        // Some providers and external agents report no usage at all. The bar then shows an
        // estimate for the step (about four characters a token) rather than a flat zero.
        let requestChars = systemPromptWithTools.count
            + messagesForRequest.reduce(0) { $0 + $1.content.count }
            + availableTools.reduce(0) { $0 + $1.description.count + $1.parametersJsonSchema.count }
        let stepPrompt = snap.promptTokens > 0 ? snap.promptTokens : max(1, requestChars / 4)
        // The headline number follows the same rule as the budget: on a local engine with a
        // prefix cache, a step's reported prompt re-counts everything already cached, so summing
        // them showed 1,000,000 "tokens" for a turn that read ~150K once.
        if CompactionSummarizer.isLocal(provider.kind), previousShownStepPrompt > 0, stepPrompt >= previousShownStepPrompt {
            shownPromptTokens += stepPrompt - previousShownStepPrompt
        } else {
            shownPromptTokens += stepPrompt
        }
        previousShownStepPrompt = stepPrompt
        shownCompletionTokens += snap.completionTokens > 0
            ? snap.completionTokens
            : TokenAccounting.estimate(accumulator.message.content + (accumulator.message.reasoning ?? ""))
        // What the composer's context warning reads: the size of this one request. A provider's
        // figure more than twice what the request's own text can account for is a running or
        // cached count, not the context, so the estimate stands in for it.
        let estimatedContext = max(1, requestChars / 4)
        let contextTokens = (snap.promptTokens > 0 && snap.promptTokens <= estimatedContext * 2)
            ? snap.promptTokens : estimatedContext
        AuditLog.shared.record(sessionId: session.id, event: "step_prompt", fields: [
            "reported": snap.promptTokens,
            "estimated": estimatedContext,
            "shown_context": contextTokens
        ])
        accumulator.setBilled(prompt: shownPromptTokens, completion: shownCompletionTokens, lastPrompt: contextTokens)
        if turnPromptTokens + turnCompletionTokens > maxTurnTokens {
            accumulator.setHalt(
                reason: "token_budget",
                text: "Turn token budget exceeded (\(turnPromptTokens + turnCompletionTokens) > \(maxTurnTokens)). Press Continue to resume."
            )
            halted = true
            return true
        }

        let spent = TurnCost.usd(model: model, promptTokens: turnPromptTokens, completionTokens: turnCompletionTokens)
        if TurnCost.exceeds(limit: loadedSettings.maxTurnCostUSD, spent: spent) {
            accumulator.setHalt(
                reason: "cost_budget",
                text: "Turn spend limit reached (\(TurnCost.format(spent)) of \(TurnCost.format(loadedSettings.maxTurnCostUSD))). Press Continue to keep going."
            )
            halted = true
            return true
        }
        return false
    }

    /// The tool calls the step asked for, native or written as text.
    func collectToolCalls(_ step: StreamedStep) async -> [PendingCall] {
        let turnTextBefore = step.turnTextBefore
        let toolCallCollector = step.toolCallCollector
        // Gather tool calls from either native API streaming or Markdown ReAct fallbacks
        var pendingCallsToExecute: [(id: String, tool: String, args: String)] = []
        let nativeEmittedToolCalls = toolCallCollector.snapshot()

        if !nativeEmittedToolCalls.isEmpty {
            for tc in nativeEmittedToolCalls {
                pendingCallsToExecute.append((id: tc.id, tool: tc.toolName, args: tc.argumentsJson))
            }
        } else {
            let newlyGeneratedDelta = String(accumulator.fullText.dropFirst(turnTextBefore.count))
            let knownMCP = Set((await MCPClientManager.shared.advertisedToolNames()).values.flatMap { $0 })
            var parsedMarkdownCalls = AgentRunner.shared.parseToolCalls(from: newlyGeneratedDelta, knownMCP: knownMCP)
            // Fall back to the whole turn only when this step produced no text at all (the
            // accumulator can be reconciled to a shorter string mid-turn). `fullText` keeps the
            // raw call syntax of every earlier step, so parsing it in any other case replayed
            // calls that had already run — an edit applied twice fails "old_string not found",
            // and a replayed file_write overwrites newer content with older.
            if parsedMarkdownCalls.isEmpty,
               newlyGeneratedDelta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !accumulator.fullText.isEmpty {
                parsedMarkdownCalls = AgentRunner.shared.parseToolCalls(from: accumulator.fullText, knownMCP: knownMCP)
                    .filter { !textCallsAlreadyRun.contains(AgentRunner.callSignature($0.tool, $0.args)) }
            }
            for parsed in parsedMarkdownCalls {
                textCallsAlreadyRun.insert(AgentRunner.callSignature(parsed.tool, parsed.args))
                pendingCallsToExecute.append((id: UUID().uuidString, tool: parsed.tool, args: parsed.args))
            }
        }
        return pendingCallsToExecute
    }

    /// A step with no tool calls: the answer, an empty reply to retry, or an announced action
    /// the model has to be told to carry out.
    func answerOrNudge(_ step: StreamedStep) async -> StepOutcome {
        let turnTextBefore = step.turnTextBefore
        let nativeEmittedToolCalls = step.toolCallCollector.snapshot()
        let newlyGeneratedDelta = String(accumulator.fullText.dropFirst(turnTextBefore.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if newlyGeneratedDelta.isEmpty && nativeEmittedToolCalls.isEmpty {
            // Empty model turn — do not silently finalize an blank streaming bubble.
            // Retry inside the turn: an automatic Continue re-sends the whole transcript as a
            // new turn, so a stall (common right after a tool result on a local model) costs far
            // more than asking again here.
            if emptyStepRetries < Self.maxEmptyStepRetries {
                emptyStepRetries += 1
                accumulator.appendNotice("Model returned no tokens; retrying (\(emptyStepRetries)/\(Self.maxEmptyStepRetries))…")
                return .nextStep
            }
            accumulator.setHalt(
                reason: "empty_response",
                text: "The model returned an empty response. Press Continue to try again."
            )
            halted = true
            return .endTurn
        } else {
            // Only text that *ends* on an announced action counts: matching anywhere
            // nudged finished answers ("…now let me know if you'd like changes").
            let hasUnfulfilledActionIntent = AutoContinuePolicy.endsWithUnfulfilledIntent(newlyGeneratedDelta)
                && newlyGeneratedDelta.count < 1200 && intentNudges < Self.maxIntentNudges

            if hasUnfulfilledActionIntent {
                intentNudges += 1
                // No tool is named: this used to point at `call_tool_by_name`, the first MCP
                // tool, or a literal `mcp_call` with `{}`, which failed when no MCP server
                // was connected and steered the model away from the tool it meant.
                let nudgeMsg = ChatMessage(
                    sessionId: session.id,
                    role: .user,
                    content: """
                    [System Command]: You described a next step but did not call a tool. \
                    If you meant to act, call the tool you intended now, with real arguments, \
                    and no more prose first. If you are finished, give the final answer.
                    """
                )
                // What it said goes in first, or the nudge answers a message the model
                // is never shown.
                workingMessages.append(ChatMessage(
                    sessionId: session.id,
                    role: .assistant,
                    content: accumulator.stepText(from: turnTextBefore.count)
                ))
                workingMessages.append(nudgeMsg)
                return .nextStep
            } else {
                // The agent thinks it is done. Did it check its work, and stay in scope?
                if loadedSettings.completionChecks, completionNudges < CompletionCheck.maxNudges,
                   let problem = CompletionCheck.problem(
                    log: completionLog, request: workingMessages.last(where: ContextCompactor.isPersonRequest)?.content ?? "",
                    finalText: newlyGeneratedDelta, workspacePath: workspace.folderPath
                   ) {
                    completionNudges += 1
                    accumulator.appendNotice("Completion check (\(completionNudges)/\(CompletionCheck.maxNudges)): the agent was sent back.")
                    workingMessages.append(ChatMessage(
                        sessionId: session.id, role: .assistant, content: accumulator.stepText(from: turnTextBefore.count)
                    ))
                    workingMessages.append(ChatMessage(sessionId: session.id, role: .user, content: "[System Command]: " + problem))
                    return .nextStep
                }
                // A Stop hook can disagree: it is how a department's
                // checker (a build, a document verifier) stands between "done" and actually done.
                stopHookRan = true
                let verdict = await ToolHooks.run(
                    .stop, input: ["stop_reason": "end_turn", "last_message": String(newlyGeneratedDelta.prefix(4000))],
                    workspaceRoot: workspace.folderPath, sessionId: session.id
                )
                for notice in verdict.notices { accumulator.appendNotice(notice) }
                if let reason = verdict.blockReason, stopHookRefusals < Self.maxStopHookRefusals {
                    stopHookRefusals += 1
                    stopHookRan = false
                    accumulator.appendNotice("Verification failed (\(stopHookRefusals)/\(Self.maxStopHookRefusals)); the agent was sent back to fix it.")
                    workingMessages.append(ChatMessage(
                        sessionId: session.id, role: .assistant, content: accumulator.stepText(from: turnTextBefore.count)
                    ))
                    workingMessages.append(ChatMessage(
                        sessionId: session.id, role: .user,
                        content: "[System Command]: The check that runs before you may finish reported a problem. Fix it, run the check again yourself, and only then give the final answer.\n\n" + String(reason.prefix(6000))
                    ))
                    return .nextStep
                }
                finalStepText = accumulator.stepText(from: turnTextBefore.count)
                finishedNaturally = true
                return .endTurn
            }
        }
    }
}
