import Foundation
import SwiftOpenWorkCore
import SwiftOpenWorkStorage

/// One turn of the agent loop: a person's message in, the agent's reply out, with as many model
/// steps and tool calls in between as it takes.
///
/// `AgentRunner.run` used to be a single function holding all of this. The turn's state lives here
/// as properties, and each phase is a method: load the tools, build the prompt, then per step
/// stream the model, account for it, gather its tool calls, gate and run each one, and feed the
/// results back.
@MainActor
final class AgentTurn {
    typealias PendingCall = (id: String, tool: String, args: String)

    /// What a step decided about the turn.
    enum StepOutcome { case nextStep, endTurn }

    /// What streaming one model reply left behind for the rest of the step.
    struct StreamedStep {
        /// The turn's text before this step, so the step's own text can be cut out of the whole.
        let turnTextBefore: String
        let messagesForRequest: [ChatMessage]
        let snap: (text: String, reasoning: String, promptTokens: Int, completionTokens: Int)
        let stopper: AgentStreamStopper
        let toolCallCollector: AgentToolCallCollector
        let thinkingCollector: AgentThinkingBlockCollector
    }

    /// What the model is told one tool call did.
    struct CallOutcome {
        var output: String
        var success: Bool
        var error: String?
        var producedImages: [String]
    }

    // MARK: - What the turn was started with

    let session: Session
    let baseAgent: Agent
    let provider: ModelProvider
    let model: ModelInfo
    let workspace: Workspace
    let allAgents: [Agent]
    let onMessageUpdated: (ChatMessage) -> Void
    let onSubAgentTaskCreated: (SubAgentTask) -> Void
    let onSubAgentTaskUpdated: (SubAgentTask) -> Void
    let onInterAgentMessage: (AgentMessage) -> Void
    let onSessionTodosUpdated: (([SessionTodoItem]) -> Void)?
    let onModelContextUpdated: ((ModelContextSnapshot) -> Void)?
    let group: GroupChat.Turn?

    /// `baseAgent`, or in a group chat the same agent told who else is in the room.
    let agent: Agent
    let groupToolless: Bool
    let effectiveReasoningEffort: ReasoningEffort
    let assistantMsgId: String
    let assistantMsg: ChatMessage
    let lastPrompt: String
    let accumulator: AgentStreamAccumulator
    let loadedSettings: AppSettings
    let maxIterations: Int
    let maxTurnTokens: Int

    // MARK: - Set while preparing the turn

    var mailboxId = ""
    var planModeActive = false
    var availableTools: [Tool] = []
    var disabledToolNames: Set<String> = []
    var casualChat = false
    var inventoryPrompt = false
    var mcpTools: [Tool] = []
    var mcpPromptSummary = ""
    var canDelegate = false
    var deferredBuiltIns: [Tool] = []
    var teamSection = ""
    /// The department's shared instructions and notes, who leads it, and (for a lead) its team. See `TeamMapLogic`.
    var departmentSection = ""
    var teamState = TeamMapState()
    /// Says on the first bubble who the message was routed to, when a tag chose the agent.
    let routingNotice: String?
    var instructionsSection = ""
    var workspaceSnapshot: WorkspaceContext.Snapshot?
    var workspaceSection = ""
    var skillsSection = ""
    var workingMessages: [ChatMessage] = []
    var currentRequestId: String?
    var systemPromptWithTools = ""

    // MARK: - Running state of the loop

    var iteration = 0
    // The last step's reply, when the turn ended on an answer rather than on tool calls.
    var finalStepText: String?

    var turnPromptTokens = 0
    var lastStepPrompt = 0
    // What the composer's Sent / Recv show: reported usage, or an estimate where none came.
    var shownPromptTokens = 0
    var previousShownStepPrompt = 0
    var shownCompletionTokens = 0
    var turnCompletionTokens = 0
    var identicalToolCounts: [String: Int] = [:]
    /// Signatures of calls parsed from the model's text and already sent to run this turn.
    var textCallsAlreadyRun = Set<String>()
    var askUserStreak = 0
    var halted = false
    var finishedNaturally = false
    /// The Stop hook already ran at the point the agent tried to finish; `finish()` must not run it again.
    var stopHookRan = false
    /// Times a Stop hook refused the finish this turn, and the most it may.
    var stopHookRefusals = 0
    /// What this turn did, for `CompletionCheck` to judge before the agent may say it is done.
    var completionLog = CompletionCheck.Log()
    var completionNudges = 0
    static let maxStopHookRefusals = 3
    /// "You said you'd act but called no tool" nudges this turn, and the most it may send.
    var intentNudges = 0
    static let maxIntentNudges = 3
    // Set when a tool result this iteration marked settled progress — a green test run, a
    // clean tree — which is the cheapest moment to compact.
    var reachedMilestoneThisIteration = false
    // Consecutive MCP results that will not finish the job by being retried. Escalates to a
    // nudge, then to pulling MCP out of the tool list for the rest of the turn.
    var mcpDeadEnds = 0
    var warnedMcpStall = false
    /// Consecutive failures per (tool, arguments) pair, for `identicalFailureLimit`.
    var repeatedFailures: [String: Int] = [:]
    /// Calls in a row that failed or found nothing, whatever they were. The identical-call checks
    /// miss a model that keeps trying *different* things that all come back empty (a glob, then a
    /// grep, then `psql`, then `docker`), and every one of those rounds re-sends the conversation.
    var unproductiveStreak = 0
    nonisolated static let unproductiveNudgeAt = 4
    nonisolated static let unproductiveHaltAt = 8
    /// Failures on a path that does not exist, by (tool, path) — arguments other than the path
    /// ignored — with the last error text so a block can repeat its "Did you mean" hint.
    var missingPathFailures: [String: (count: Int, hint: String)] = [:]
    /// Successful file reads this turn, by call signature, for `unchangedReadNote`.
    var readLog: [String: AgentRunner.RecordedRead] = [:]
    /// Empty model replies retried inside this turn, and how many are allowed before it halts.
    var emptyStepRetries = 0
    static let maxEmptyStepRetries = 3
    var mcpDisabledThisTurn = false
    /// Consecutive steps that made exactly one read-only call. Each step re-sends the whole
    /// conversation, so a model that reads one file per step spends its round cap on exploring;
    /// see `batchingNudge`.
    var soloReadSteps = 0
    /// How many rounds the turn may take now: `maxIterations`, plus one more allowance each time
    /// `extendRoundLimitIfProgressing` lets a turn that is still getting somewhere carry on.
    var roundLimit = 0
    var roundExtensions = 0
    /// Successful tool calls in the step that just ran. A step whose calls all failed is not progress.
    var succeededCallsThisStep = 0
    /// Round-cap extensions are off: a 25-round cap silently became 75 rounds, each re-sending the whole
    /// conversation, and that is where the tokens went. The person presses Continue instead. Was: a
    /// 25-round setting means at most 75 rounds before the person is asked.
    nonisolated static let maxRoundExtensions = 0

    init(
        session: Session,
        agent baseAgent: Agent,
        provider: ModelProvider,
        model: ModelInfo,
        workspace: Workspace,
        allAgents: [Agent],
        reasoningOverride: ReasoningEffort?,
        onMessageUpdated: @escaping (ChatMessage) -> Void,
        onSubAgentTaskCreated: @escaping (SubAgentTask) -> Void,
        onSubAgentTaskUpdated: @escaping (SubAgentTask) -> Void,
        onInterAgentMessage: @escaping (AgentMessage) -> Void,
        onSessionTodosUpdated: (([SessionTodoItem]) -> Void)?,
        onModelContextUpdated: ((ModelContextSnapshot) -> Void)?,
        group: GroupChat.Turn?,
        routingNotice: String? = nil
    ) {
        // In a group chat this is one speaker's turn. The speaker is told who else is in the room
        // and how it was addressed; the bubble below is still stamped with the original agent.
        let agent: Agent = {
            guard let group else { return baseAgent }
            var speaker = baseAgent
            speaker.systemPrompt = GroupChat.persona(
                base: baseAgent.systemPrompt,
                names: group.roster,
                self: baseAgent.name,
                role: group.role,
                requestedBy: group.requestedBy
            )
            return speaker
        }()
        // A re-plan turn revises the agent's own notes; it does not act. See `GroupChat.Role`.
        let groupToolless = group.map { !$0.role.usesTools } ?? false
        // The chat composer's "Reasoning" pill overrides the agent's own configured effort for
        // this turn when set; nil (no override) preserves the agent's own setting.
        let effectiveReasoningEffort = reasoningOverride ?? agent.reasoningEffort
        let assistantMsgId = UUID().uuidString
        let initialMsg = ChatMessage(
            id: assistantMsgId,
            sessionId: session.id,
            role: .assistant,
            content: "",
            agentId: baseAgent.id,
            agentName: baseAgent.name,
            agentAvatar: agent.avatar,
            agentColor: agent.color,
            modelId: model.id,
            providerId: provider.id,
            timestamp: Date(),
            isStreaming: true
        )
        let loadedTeam = PersistenceManager.shared.loadTeamMap()
        var stamped = initialMsg
        stamped.department = loadedTeam.department(of: baseAgent.id)
        let assistantMsg = stamped

        self.teamState = loadedTeam
        self.routingNotice = routingNotice
        self.departmentSection = TeamMapLogic.promptSection(for: baseAgent, agents: allAgents, state: loadedTeam)
        self.session = session
        self.baseAgent = baseAgent
        self.provider = provider
        self.model = model
        self.workspace = workspace
        self.allAgents = allAgents
        self.onMessageUpdated = onMessageUpdated
        self.onSubAgentTaskCreated = onSubAgentTaskCreated
        self.onSubAgentTaskUpdated = onSubAgentTaskUpdated
        self.onInterAgentMessage = onInterAgentMessage
        self.onSessionTodosUpdated = onSessionTodosUpdated
        self.onModelContextUpdated = onModelContextUpdated
        self.group = group
        self.agent = agent
        self.groupToolless = groupToolless
        self.effectiveReasoningEffort = effectiveReasoningEffort
        self.assistantMsgId = assistantMsgId
        self.assistantMsg = assistantMsg
        self.lastPrompt = session.messages.last(where: { $0.role == .user })?.content ?? ""
        self.accumulator = AgentStreamAccumulator(
            initialMessage: assistantMsg,
            onUpdate: onMessageUpdated
        )
        let loadedSettings = PersistenceManager.shared.loadSettings()
        self.loadedSettings = loadedSettings
        self.maxIterations = max(1, loadedSettings.maxAutonomousIterations)
        // 0 means the user turned the budget off.
        self.maxTurnTokens = loadedSettings.maxTurnTokens <= 0 ? Int.max : loadedSettings.maxTurnTokens
    }

    // MARK: - The turn

    func run() async {
        defer {
            // Never leave a bubble stuck on isStreaming after cancel / MCP hang recovery.
            if accumulator.message.isStreaming {
                accumulator.finalize()
            }
        }
        announceStart()
        let modTurnStarted = Date()
        await ModHost.shared.turnStart(text: lastPrompt, turnId: session.id)

        // Delegation is the model's decision, made with `agent_spawn`.
        //
        // This used to be decided by keywords: any prompt containing "build", "create", "project",
        // "research", "analyze", "agent", "team", "subagent" or "refactor" sent the *whole prompt*
        // to the first two team members at once, before the lead did anything, each with a
        // six-step budget. "Create a note" was enough. On a single local model that meant
        // re-reading the prompt for every agent switch and two budget-starved copies of the same
        // job — a scheduled brief took over ten minutes and its research sub-agent ran out of
        // steps every time. The lead is now told who its team is and delegates a specific
        // sub-task when one is worth handing off; see `teamPromptSection`.

        // This turn's inbox for `agent_message`: sub-agents it spawns can reach it, and it reads
        // what arrived after each round of tool results.
        mailboxId = AgentMailbox.shared.register(
            sessionId: session.id, agentId: baseAgent.id, agentName: baseAgent.name, task: "leading this chat"
        )
        defer { AgentMailbox.shared.unregister(mailboxId) }

        await loadTools()
        await addModTools()
        await describeMCPTools()
        trimToolsForThisTurn()
        await loadProjectContext()
        guard await prepareTranscript() else { return }

        // Promotion is turn-scoped: a catalog harvested against an earlier server set must not
        // leak into this turn as callable tools that no longer resolve.
        await MCPPromotedToolRegistry.shared.reset(owner: session.id)
        await buildSystemPrompt()

        readLog = AgentRunner.seedReadLog(transcript: workingMessages, workspaceRoot: workspace.folderPath)
        roundLimit = maxIterations
        steps: while iteration < roundLimit || extendRoundLimitIfProgressing() {
            switch await runStep() {
            case .nextStep: continue steps
            case .endTurn: break steps
            }
        }

        await finish()
        await ModHost.shared.turnComplete(
            answer: String(accumulator.message.content.suffix(8000)),
            durationMs: Int(Date().timeIntervalSince(modTurnStarted) * 1000),
            aborted: halted || Task.isCancelled, turnId: session.id,
            inputTokens: turnPromptTokens, outputTokens: turnCompletionTokens
        )
    }

    // MARK: - Ending the turn

    func finish() async {
        if !halted && !finishedNaturally && iteration >= roundLimit {
            accumulator.setHalt(
                reason: "round_cap",
                text: "Reached the autonomous round cap (\(roundLimit)). Press Continue to keep going from here."
            )
        }

        // The nudges steered this turn only; saved, they were replayed on every later turn.
        var modelContext = AgentRunner.droppingHarnessNudges(workingMessages)
        if let finalStepText {
            modelContext.append(ChatMessage(
                id: assistantMsgId, sessionId: session.id, role: .assistant, content: finalStepText
            ))
        }
        // Not for a group: `modelHistory()` ignores it there, since it is one speaker's view.
        if group == nil { onModelContextUpdated?(ModelContextSnapshot(
            coveredMessageIds: session.messages.map(\.id) + [assistantMsgId],
            messages: modelContext
        )) }

        accumulator.finalize()
        AuditLog.shared.record(sessionId: session.id, event: "turn_end", fields: [
            "reason": accumulator.message.haltReason ?? (finishedNaturally ? "completed" : "incomplete"),
            "prompt_tokens": turnPromptTokens, "completion_tokens": turnCompletionTokens, "iterations": iteration,
            "cost_usd": TurnCost.usd(model: model, promptTokens: turnPromptTokens, completionTokens: turnCompletionTokens),
        ])
        if !stopHookRan {
            _ = await ToolHooks.run(
                .stop,
                input: ["stop_reason": accumulator.message.haltReason ?? (finishedNaturally ? "end_turn" : "incomplete")],
                workspaceRoot: workspace.folderPath, sessionId: session.id
            )
        }
    }
}
