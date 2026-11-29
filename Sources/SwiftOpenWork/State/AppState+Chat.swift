import Foundation
import AppKit
import SwiftUI
import Combine
import SwiftOpenWorkCore
import SwiftOpenWorkStorage
import SwiftOpenWorkLocalInference
import SwiftOpenWorkEngine

@MainActor
extension AppState {
    // MARK: - Chat & Execution
    /// Send a chat turn.
    ///
    /// `onFinished` reports whether the turn actually ran. It exists because callers that record
    /// an outcome cannot otherwise tell: this method returns immediately, and returns *early*
    /// when a turn is already generating. "Run now" on an automation used to write
    /// `lastStatus = "Completed"` on the line after calling this, so a run rejected by the
    /// `isGenerating` guard was filed as a success without a single token being generated.
    public func sendMessage(
        text: String,
        attachments: [MessageAttachment] = [],
        onFinished: ((Bool) -> Void)? = nil
    ) {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A command the user defined sends its saved prompt in place of what was typed.
        let trimmed = SlashCommands.expand(typed, custom: customSlashCommands) ?? typed
        guard !trimmed.isEmpty else { onFinished?(false); return }

        // Queue a follow-up instead of dropping the message when a turn is already running.
        if isGenerating {
            // A second message while one is queued is added to it, not swapped in: replacing
            // threw away what the person had already typed.
            if let queued = queuedFollowUp {
                queuedFollowUp = QueuedComposerMessage(text: queued.text + "\n\n" + trimmed, attachments: queued.attachments + attachments)
            } else {
                queuedFollowUp = QueuedComposerMessage(text: trimmed, attachments: attachments)
            }
            composerText = ""
            showToast("Queued — sends when this turn finishes")
            onFinished?(false)
            return
        }

        guard var session = currentSession else {
            createNewSession()
            sendMessage(text: text, attachments: attachments, onFinished: onFinished)
            return
        }

        // Anything the user actually chose to send resets the auto-continue chain — only a run
        // of turns this method itself generated (the exact auto-continue prompt, sent because
        // nothing else did) should ever count against the cap.
        if !AutoContinuePolicy.isContinuePrompt(trimmed) {
            autoContinueChainCounts[session.id] = 0
            resumeTasks[session.id]?.cancel()
        }

        // Handle slash commands
        if trimmed.hasPrefix("/") {
            if handleSlashCommand(trimmed) {
                composerText = ""
                onFinished?(false)
                return
            }
        }

        let enriched = ComposerContextMentions.enrich(
            text: trimmed,
            workspacePath: currentWorkspace.folderPath
        )
        let modelContent = enriched.modelText

        let userMsg = ChatMessage(
            sessionId: session.id,
            role: .user,
            content: modelContent,
            timestamp: Date(),
            attachments: attachments
        )

        session.messages.append(userMsg)
        
        // Name the session after its first real message; slash commands do not count.
        if Session.isTitleCandidate(trimmed),
           session.messages.filter({ $0.role == .user && Session.isTitleCandidate($0.content) }).count == 1 {
            session.title = String(trimmed.prefix(35))
        }
        session.recordActivity(providers: providers)

        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx] = session
        }
        persistence.saveSessions(sessions)

        composerText = ""

        // "Prefer local, never silently reach the network." A local provider that is switched off
        // used to fall through to the first *enabled* provider in array order, which on a typical
        // configuration is a cloud one sitting earlier in the list than the local engine — so a
        // turn the user believed was local was answered over the network, with nothing said.
        if let resolution = currentProviderResolution, resolution.mustRefuse,
           let reason = resolution.refusalMessage {
            let refusal = ChatMessage(
                sessionId: session.id,
                role: .assistant,
                content: reason,
                isError: true
            )
            session.messages.append(refusal)
            if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[idx] = session
            }
            persistence.saveSessions(sessions)
            onFinished?(false)
            flushQueuedFollowUp()
            return
        }

        isGenerating = true
        turnStartedAt = Date()

        let provider = currentProvider
        let model = currentModel
        let workspace = currentWorkspace
        let allAgentsList = agents
        // One agent for an ordinary chat; in a group, one step per speaker, in the order the
        // message addressed them. See `GroupChat.plan`.
        let plan = turnPlan(for: session, userText: trimmed)

        currentExecutionTask?.cancel()
        // Names this turn. A turn that was stopped (or steered) finishes unwinding later, and must
        // not mark the turn that replaced it as finished.
        let turnToken = UUID()
        activeTurnToken = turnToken
        currentExecutionTask = Task { [weak self] in
            // Speakers run one after another: each reads what the last one said. The queue can grow
            // mid-turn: an agent the user named may hand part of the work to a teammate by
            // @mentioning them (see `GroupChat.Relay` for the limits).
            var relay = plan.relay
            var upcoming: (step: TurnStep, speaker: GroupChat.Speaker?)? = plan.solo.map { ($0, nil) }
            if upcoming == nil, let first = relay?.next(),
               let step = plan.stager?.step(first.speaker, requestedBy: first.requestedBy, notice: plan.notice, startsTurn: true) {
                upcoming = (step, first.speaker)
            }
            var directed = plan.queue
            var stepIndex = 0
            while let current = upcoming {
                let step = current.step
                upcoming = nil
                let stepSession = stepIndex == 0
                    ? session
                    : (self?.sessions.first(where: { $0.id == session.id }) ?? session)
                await AgentRunner.shared.run(
                    session: stepSession,
                    agent: step.agent,
                    provider: provider,
                    model: model,
                    workspace: workspace,
                    allAgents: allAgentsList,
                    reasoningOverride: step.reasoning,
                    onMessageUpdated: { [weak self] updatedMsg in
                        guard let self = self else { return }
                        if let sIdx = self.sessions.firstIndex(where: { $0.id == session.id }) {
                            if let mIdx = self.sessions[sIdx].messages.firstIndex(where: { $0.id == updatedMsg.id }) {
                                self.sessions[sIdx].messages[mIdx] = updatedMsg
                            } else {
                                self.sessions[sIdx].messages.append(updatedMsg)
                            }
                            if !updatedMsg.isStreaming {
                                self.sessions[sIdx].recordActivity(providers: self.providers)
                            }
                            // Every streamed chunk lands here. Saving each one rewrote all chat
                            // history tens of times a second; once a second is enough while it
                            // streams, and the finished message is always saved.
                            let now = Date()
                            if !updatedMsg.isStreaming || now.timeIntervalSince(self.lastStreamingSessionSave) >= 1 {
                                self.lastStreamingSessionSave = now
                                self.persistence.saveSessions(self.sessions)
                            }
                        }
                    },
                    onSubAgentTaskCreated: { [weak self] subTask in
                        guard let self = self else { return }
                        self.activeSubAgentTasks.append(subTask)
                        if let sIdx = self.sessions.firstIndex(where: { $0.id == session.id }) {
                            self.sessions[sIdx].activeSubAgentTasks.append(subTask)
                        }
                    },
                    onSubAgentTaskUpdated: { [weak self] subTask in
                        guard let self = self else { return }
                        if let idx = self.activeSubAgentTasks.firstIndex(where: { $0.id == subTask.id }) {
                            self.activeSubAgentTasks[idx] = subTask
                        }
                        if let sIdx = self.sessions.firstIndex(where: { $0.id == session.id }) {
                            if let tIdx = self.sessions[sIdx].activeSubAgentTasks.firstIndex(where: { $0.id == subTask.id }) {
                                self.sessions[sIdx].activeSubAgentTasks[tIdx] = subTask
                            }
                        }
                    },
                    onInterAgentMessage: { [weak self] msg in
                        guard let self = self else { return }
                        self.interAgentMessages.append(msg)
                        if let sIdx = self.sessions.firstIndex(where: { $0.id == session.id }) {
                            self.sessions[sIdx].interAgentMessages.append(msg)
                        }
                    },
                    onSessionTodosUpdated: { [weak self] todos in
                        guard let self = self else { return }
                        self.updateSessionTodos(todos, sessionId: session.id)
                    },
                    onModelContextUpdated: { [weak self] snapshot in
                        guard let self = self,
                              let sIdx = self.sessions.firstIndex(where: { $0.id == session.id }) else { return }
                        self.sessions[sIdx].modelContext = snapshot
                    },
                    group: step.group,
                    routingNotice: step.notice
                )

                // An agent the message's tags named is next, after the one before it finished.
                if current.speaker == nil {
                    guard !Task.isCancelled, !directed.isEmpty else { break }
                    stepIndex += 1
                    upcoming = (directed.removeFirst(), nil)
                    continue
                }
                // Did this agent ask a teammate to take something on?
                guard let speaker = current.speaker, !Task.isCancelled else { break }
                if let reply = self?.sessions.first(where: { $0.id == session.id })?.messages
                    .last(where: { $0.role == .assistant && $0.agentId == step.agent.id }),
                   !reply.isError {
                    relay?.didSpeak(speaker, reply: reply.content)
                }
                stepIndex += 1
                while let next = relay?.next() {
                    if let step = plan.stager?.step(next.speaker, requestedBy: next.requestedBy, notice: nil, startsTurn: false) {
                        upcoming = (step, next.speaker)
                        break
                    }
                }
            }

            // Seal the turn's baseline before anything can call beginTurn again. The in-memory
            // window still dies with the next turn; this is the copy that outlives a relaunch.
            await SessionCheckpointStore.sealCurrentTurn(
                sessionId: session.id, messageId: userMsg.id, label: trimmed
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.activeTurnToken == turnToken else {
                    // Superseded by Stop or Steer: the state belongs to whatever replaced it.
                    self.persistence.saveSessions(self.sessions)
                    onFinished?(true)
                    return
                }
                self.activeTurnToken = nil
                self.isGenerating = false
                self.currentExecutionTask = nil
                self.persistence.saveSessions(self.sessions)
                onFinished?(true)
                self.refreshLoadedMLXModels()
                self.announceTurnFinished()
                self.refreshRestorePoints()
                self.refreshPullRequest()
                // A follow-up the user actually queued outranks resuming on our own — it is
                // newer instructions, not just "keep going."
                if self.queuedFollowUp != nil {
                    self.flushQueuedFollowUp()
                } else {
                    self.maybeAutoContinue(sessionId: session.id)
                }
            }
        }
    }

    /// One speaker's turn: who, and (in a group) how they were addressed.
    struct TurnStep {
        var agent: Agent
        var group: GroupChat.Turn?
        /// The composer's "Reasoning" pill applied to this agent's own setting: off forces no
        /// reasoning regardless of the agent's own setting; on guarantees some, even if the agent
        /// defaults to off.
        var reasoning: ReasoningEffort
        /// Says on the bubble that a tag (a department, everyone) chose this agent.
        var notice: String? = nil
    }

    func reasoningOverride(for agent: Agent) -> ReasoningEffort {
        isReasoningEnabled ? (agent.reasoningEffort == .off ? .medium : agent.reasoningEffort) : .off
    }

    /// Builds `TurnStep`s for the agents of one group chat.
    struct GroupStager: Sendable {
        var room: [Agent]
        var names: [String: String]
        var roster: [String]
        var reasoning: [String: ReasoningEffort]

        func step(_ speaker: GroupChat.Speaker, requestedBy: String?, notice: String?, startsTurn: Bool) -> TurnStep? {
            guard let agent = room.first(where: { $0.id == speaker.id }) else { return nil }
            let requester = requestedBy.flatMap { names[$0] }
            return TurnStep(
                agent: agent,
                group: GroupChat.Turn(
                    names: names,
                    roster: roster,
                    role: speaker.role,
                    notice: notice ?? requester.map { "\($0) asked \(agent.name) to take this." },
                    startsTurn: startsTurn,
                    requestedBy: requester
                ),
                reasoning: reasoning[agent.id] ?? .off
            )
        }
    }

    /// Who answers one user message: a single agent for an ordinary chat, or a group's opening
    /// speakers plus the queue that handoffs can add to.
    struct TurnPlan: Sendable {
        var solo: TurnStep?
        var stager: GroupStager?
        var relay: GroupChat.Relay?
        /// Says who is acting, on the first speaker's bubble.
        var notice: String?
        /// Further agents a message's tags named, who answer after `solo`, one at a time.
        var queue: [TurnStep] = []
    }

    /// `userText` is what the user typed, not the file-enriched version the model sees, so a
    /// mention inside an attached file cannot pick a speaker.
    func turnPlan(for session: Session, userText: String) -> TurnPlan {
        let room = participants(of: session)
        guard session.isGroup, room.count >= 2 else {
            // `@Department`, `@agent` and `@everyone` pick who answers; with no tag it is the chat's agent.
            let tagged = taggedSteps(for: userText, reasoning: { reasoningOverride(for: $0) })
            for name in tagged.emptyTags { showToast("\(name) has no agents yet.") }
            if let first = tagged.steps.first {
                return TurnPlan(solo: first, queue: Array(tagged.steps.dropFirst()))
            }
            let solo = currentAgent
            return TurnPlan(solo: TurnStep(agent: solo, group: nil, reasoning: reasoningOverride(for: solo)))
        }

        let people = room.map { GroupChat.Participant(id: $0.id, name: $0.name) }
        let names = Dictionary(people.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let plan = GroupChat.plan(text: userText, participants: people, followUp: session.groupFollowUp)
        return TurnPlan(
            stager: GroupStager(
                room: room,
                names: names,
                roster: room.map(\.name),
                reasoning: Dictionary(room.map { ($0.id, reasoningOverride(for: $0)) }, uniquingKeysWith: { first, _ in first })
            ),
            relay: GroupChat.Relay(speakers: plan.speakers, excluded: plan.excluded, participants: people),
            notice: plan.notice
        )
    }

    /// Send another Continue on the model's behalf when a turn ended without finishing and
    /// without asking the user anything — see `AutoContinuePolicy`.
    func maybeAutoContinue(sessionId: String) {
        guard settings.autoContinueUntilDone else { return }
        guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
        guard let last = session.messages.last(where: { $0.role == .assistant }) else { return }

        // Out of usage on an account: nothing helps until it resets, so wait for that moment
        // and resume then, rather than leaving the work parked until the user comes back.
        if let resume = AutoContinuePolicy.usageLimitResume(in: last.content), last.haltReason != "stopped" {
            scheduleResume(sessionId: sessionId, at: resume, anchor: session.messages.count)
            return
        }

        let pendingTodos = session.todos.contains { $0.status != .done }
        let transient = (last.isError || last.haltReason == nil) && AutoContinuePolicy.isTransientProviderError(last.content)
        if last.isError && !transient { return }
        guard transient || AutoContinuePolicy.shouldAutoContinue(
            haltReason: last.haltReason,
            finalText: last.content,
            pendingTodos: pendingTodos,
            external: last.providerId == "acp"
        ) else {
            autoContinueChainCounts[sessionId] = 0
            return
        }
        let count = autoContinueChainCounts[sessionId] ?? 0
        let cap = last.providerId == "acp" ? Self.externalAutoContinueChainCap : Self.autoContinueChainCap
        guard count < cap else {
            // Capped, not disabled: the ordinary halt UI (and a plain "Continue" from the user)
            // is what breaks a chain that never actually finishes.
            autoContinueChainCounts[sessionId] = 0
            return
        }
        autoContinueChainCounts[sessionId] = count + 1
        // Stalls and provider hiccups come in runs; back off so a struggling model gets room.
        let delay = (transient || last.haltReason == "empty_response") ? AutoContinuePolicy.retryDelay(attempt: count) : 0
        scheduleResume(sessionId: sessionId, at: Date().addingTimeInterval(delay), anchor: session.messages.count)
    }

    /// Sends a Continue at `date`, unless the user has said or started anything in the session
    /// since (`anchor` is the message count when this was scheduled).
    func scheduleResume(sessionId: String, at date: Date, anchor: Int) {
        resumeTasks[sessionId]?.cancel()
        let wait = date.timeIntervalSinceNow
        if wait <= 0.01 {
            resumeTasks[sessionId] = nil
            if let session = sessions.first(where: { $0.id == sessionId }) { sendMessage(text: continuePrompt(for: session)) }
            return
        }
        resumeTasks[sessionId] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.resumeTasks[sessionId] = nil
            guard !self.isGenerating,
                  let session = self.sessions.first(where: { $0.id == sessionId }),
                  session.messages.count == anchor else { return }
            self.sendMessage(text: self.continuePrompt(for: session))
        }
    }

    public func updateSessionTodos(_ todos: [SessionTodoItem], sessionId: String? = nil) {
        let id = sessionId ?? currentSessionId
        guard let id, let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].todos = todos
        persistence.saveSessions(sessions)
    }

    public func clearQueuedFollowUp() {
        queuedFollowUp = nil
    }

    /// Stop deliberately keeps the queue, so the user needs an explicit way to release it.
    public func sendQueuedFollowUpNow() {
        flushQueuedFollowUp()
    }

    func flushQueuedFollowUp() {
        guard let queued = queuedFollowUp else { return }
        queuedFollowUp = nil
        sendMessage(text: queued.text, attachments: queued.attachments)
    }

    /// Interrupt the running turn and send the queued message now. What the agent had already
    /// written and done stays; the new message continues from there. (Stop alone keeps the queue
    /// for later; Steer is "stop, and take this instead".)
    public func steerWithQueuedFollowUp() {
        guard isGenerating, queuedFollowUp != nil else { return }
        cancelCurrentGeneration()
        flushQueuedFollowUp()
    }

    public func cancelCurrentGeneration() {
        currentExecutionTask?.cancel()
        currentExecutionTask = nil
        activeTurnToken = nil
        isGenerating = false
        ToolApprovalManager.shared.rejectAllPending()
        MCPInputBroker.shared.cancelAll(sessionId: currentSessionId)
        UserChoiceManager.shared.cancelAll()
        SecretRequestManager.shared.cancelAll()
        // Keep any queued follow-up — auto-sending after Stop felt like Stop was ignored.
        if queuedFollowUp != nil {
            showToast("Stopped — queued message kept")
        } else {
            showToast("Generation cancelled")
        }
    }

    public func continueAfterHalt() {
        sendMessage(text: currentSession.map { continuePrompt(for: $0) } ?? AutoContinuePolicy.continuePrompt)
    }

    /// In a group chat, Continue goes to the agent that stopped, not to the whole room.
    ///
    /// Outside a group the same applies when the agent that stopped is not the chat's own: a task
    /// sent to a department is answered by its lead, so a bare Continue would go to the chat's
    /// agent instead and the work would never resume where it stopped.
    func continuePrompt(for session: Session) -> String {
        if !session.isGroup,
           let id = session.messages.last(where: { $0.role == .assistant })?.agentId,
           id != currentAgent.id,
           let agent = agents.first(where: { $0.id == id }) {
            if !agent.name.trimmingCharacters(in: .whitespaces).isEmpty,
               TeamMapLogic.targets(text: "@\(agent.name)", agents: agents, state: teamMap).agentIds == [agent.id] {
                return "@\(agent.name) " + AutoContinuePolicy.continuePrompt
            }
            // The name cannot be tagged unambiguously (a department shares it, or it has no
            // name), so make the agent that stopped the chat's agent; a bare Continue would
            // otherwise go to whoever the chat was set to, usually the lead.
            if session.id == currentSessionId { setActiveAgent(id) }
        }
        guard session.isGroup,
              let id = session.messages.last(where: { $0.role == .assistant })?.agentId,
              let agent = participants(of: session).first(where: { $0.id == id }) else {
            return AutoContinuePolicy.continuePrompt
        }
        return AutoContinuePolicy.continuePrompt(addressedTo: GroupChat.slugName(agent.name))
    }

    /// Jump to a `file:line` from a build or test failure.
    ///
    /// This used to reveal the file in Finder and paste an `@file:line` mention into the composer,
    /// so the only way to look at the failing line was another app. It opens in the editor now; the
    /// editor's @ button is there for when you do want to ask the agent about it.
    public func revealDiagnostic(file: String, line: Int?) {
        openInEditor(path: file, line: line)
    }

    /// Open a workspace file in the editor, at a 1-based line when given.
    ///
    /// Shows it where the user already is: Artifacts & Files has its own editor; anywhere else the
    /// inspector opens on its Editor tab, widened when it is too narrow to read code in.
    public func openInEditor(path: String, line: Int? = nil, selecting selection: (column: Int, length: Int)? = nil) {
        do {
            try EditorWorkspace.shared.open(path: path, line: line, selecting: selection, workspaceRoot: currentWorkspace.folderPath)
        } catch {
            showToast(error.localizedDescription)
            return
        }
        guard navigationDestination != .artifacts else { return }
        if navigationDestination != .chat && navigationDestination != .tools {
            navigationDestination = .chat
        }
        revealInspector(tab: .editor, minimumWidth: 560)
    }

    /// Show Find in Project in the editor, searching for the editor's selection when there is one.
    public func showProjectSearch() {
        if navigationDestination != .chat && navigationDestination != .tools {
            navigationDestination = .chat
        }
        revealInspector(tab: .editor, minimumWidth: 560)
        EditorWorkspace.shared.showProjectSearch(prefill: EditorWorkspace.shared.selectionForSearch)
    }

    /// Open the inspector on `tab`, asking for at least `minimumWidth`.
    public func revealInspector(tab: InspectorTab, minimumWidth: Double) {
        inspectorTab = tab
        isInspectorOpen = true
        if WindowLayoutStore.inspectorWidth < minimumWidth {
            inspectorWidthRequest = minimumWidth
        }
    }

    public func saveCustomSlashCommands() {
        persistence.saveSlashCommands(customSlashCommands)
    }

    /// `/usage`: what the selected Claude Code agent's login has used, as a chat message.
    func showClaudeCodeUsage() {
        guard let session = currentSession else { return }
        let agent = currentAgent
        guard let config = agent.externalAgent, let dir = ClaudeCodeUsage.configDir(for: config) else {
            showToast("/usage needs a Claude Code agent selected (Settings → External Agents)")
            return
        }
        Task { [weak self] in
            let agentSession = await ACPAgentRunner.agentSessionId(chat: session, agent: agent)
            let usage = await Task.detached { ClaudeCodeUsage.scan(configDir: dir) }.value
            guard let self, var current = self.sessions.first(where: { $0.id == session.id }) else { return }
            current.messages.append(ChatMessage(
                sessionId: session.id, role: .assistant, content: usage.summary(sessionId: agentSession),
                agentName: "Usage", agentAvatar: "chart.bar.fill", agentColor: "#0EA5E9"
            ))
            if let idx = self.sessions.firstIndex(where: { $0.id == session.id }) { self.sessions[idx] = current }
            self.persistence.saveSessions(self.sessions)
        }
    }

    func handleSlashCommand(_ command: String) -> Bool {
        let parts = command.split(separator: " ")
        guard let first = parts.first?.lowercased() else { return false }
        if handleModSlashCommand(command) { return true }
        
        switch first {
        case "/clear":
            if var session = currentSession {
                session.messages.removeAll()
                session.activeSubAgentTasks.removeAll()
                session.interAgentMessages.removeAll()
                session.todos.removeAll()
                if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
                    sessions[idx] = session
                }
                interAgentMessages.removeAll()
                activeSubAgentTasks.removeAll()
                persistence.saveSessions(sessions)
                showToast("Session cleared")
            }
            return true

        case "/compact":
            // An external agent keeps its own context, which this app cannot shrink. Claude Code
            // has a /compact of its own, so the command goes to it as the prompt; any other
            // external agent is told why nothing happened.
            if let external = currentAgent.externalAgent {
                if external.isClaudeCode { return false }
                showToast("\(currentAgent.name) manages its own context; start a new chat to reset it")
                return true
            }
            guard let session = currentSession, let idx = sessions.firstIndex(where: { $0.id == session.id }) else { return true }
            guard !session.isGroup else {
                showToast("/compact is not available in group chats")
                return true
            }
            let result = ContextCompactor.compactNow(session.modelHistory(), pinnedFacts: session.pinnedFacts)
            if result.didCompact {
                ContextSavings.shared.recordTokens(sessionId: session.id, savedTokens: max(0, result.tokensBefore - result.tokensAfter))
            }
            guard result.didCompact else {
                // A toast alone is easy to miss, so say it in the chat too.
                postCompactNote("Nothing to compact yet: the conversation is still short (about \(ContextMeter.abbreviate(result.tokensBefore)) tokens sent to the model). /compact starts to help once older steps pile up.", sessionIndex: idx)
                showToast("Nothing to compact yet")
                return true
            }
            // The chat you see is untouched; only the transcript the model is sent shrinks.
            sessions[idx].modelContext = ModelContextSnapshot(
                coveredMessageIds: session.messages.map(\.id),
                messages: result.messages
            )
            postCompactNote("Compacted what the model is sent: about \(ContextMeter.abbreviate(result.tokensBefore)) → \(ContextMeter.abbreviate(result.tokensAfter)) tokens. Your chat above is unchanged; older steps are now a short digest of the files and commands involved.", sessionIndex: idx)
            showToast("Compacted: ~\(ContextMeter.abbreviate(result.tokensBefore)) → ~\(ContextMeter.abbreviate(result.tokensAfter)) tokens")
            return true

        case "/pin", "/unpin", "/pins":
            guard let session = currentSession, let idx = sessions.firstIndex(where: { $0.id == session.id }) else { return true }
            let argument = String(command.dropFirst(first.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            switch first {
            case "/pin":
                var facts = session.pinnedFacts
                switch PinnedFacts.add(argument, to: &facts) {
                case .added(let count):
                    sessions[idx].pinnedFacts = facts
                    persistence.saveSessions(sessions)
                    showToast("Pinned (\(count)): compaction will keep it")
                case .duplicate: showToast("Already pinned")
                case .empty: showToast("Say what to pin: /pin <fact>")
                case .full: showToast("\(PinnedFacts.maxFacts) facts are pinned already; /unpin one first")
                }
            case "/unpin":
                var facts = session.pinnedFacts
                switch PinnedFacts.remove(argument, from: &facts) {
                case .removed:
                    sessions[idx].pinnedFacts = facts
                    persistence.saveSessions(sessions)
                    showToast("Unpinned")
                case .cleared(let count):
                    sessions[idx].pinnedFacts = facts
                    persistence.saveSessions(sessions)
                    showToast("Unpinned \(count) fact(s)")
                case .notFound: showToast("Nothing pinned there; /pins lists them")
                }
            default:
                sessions[idx].messages.append(ChatMessage(
                    sessionId: session.id,
                    role: .assistant,
                    content: PinnedFacts.listing(session.pinnedFacts),
                    agentName: "System Help",
                    agentAvatar: "pin.fill",
                    agentColor: "#8B5CF6"
                ))
                persistence.saveSessions(sessions)
            }
            return true

        case "/plan":
            settings.planModeEnabled.toggle()
            showToast(settings.planModeEnabled
                      ? "Plan mode on — writes blocked until exit_plan_mode"
                      : "Plan mode off")
            return true

        case "/agent":
            if parts.count > 1 {
                let query = parts.dropFirst().joined(separator: " ").lowercased()
                if let found = agents.first(where: { $0.name.lowercased().contains(query) || $0.id.lowercased().contains(query) }) {
                    setActiveAgent(found.id)
                    showToast("Switched agent to \(found.name)")
                    return true
                }
            }
            navigationDestination = .agents
            return true

        case "/model":
            if parts.count > 1 {
                let query = parts.dropFirst().joined(separator: " ").lowercased()
                for p in providers {
                    if let m = p.models.first(where: { $0.id.lowercased().contains(query) || $0.name.lowercased().contains(query) }) {
                        selectedProviderId = p.id
                        selectedModelId = m.id
                        showToast("Model switched to \(m.name)")
                        return true
                    }
                }
            }
            navigationDestination = .providers
            return true

        case "/help":
            if var session = currentSession {
                let helpMsg = ChatMessage(
                    sessionId: session.id,
                    role: .assistant,
                    content: """
                    ### SwiftOpenWork Available Slash Commands:
                    - `/agent <name>` - Switch current active agent or open Agents hub
                    - `/model <name>` - Switch active model provider or open Providers catalog
                    - `/plan` - Toggle plan mode (read-only until exit_plan_mode)
                    - `/clear` - Clear messages in this session
                    - `/usage` - Claude Code token usage for this chat and account
                    - `/compact` - Shrink what the model is sent; your chat stays as is
                    - `/pin <fact>` - Keep a fact through compaction (`/pins` lists them, `/unpin <n>` removes one)
                    - Your own commands: Settings → Slash Commands
                    - `/settings` - Jump to App Settings
                    - `/tools` - Inspect MCP & built-in tools
                    - `/memory` - Search or view long-term memory
                    - `/help` - Show this command reference

                    Tip: type `@` then a path to attach file/folder context to your prompt.
                    """,
                    agentName: "System Help",
                    agentAvatar: "questionmark.circle.fill",
                    agentColor: "#8B5CF6"
                )
                session.messages.append(helpMsg)
                if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
                    sessions[idx] = session
                }
                persistence.saveSessions(sessions)
            }
            return true

        case "/usage":
            showClaudeCodeUsage()
            return true

        case "/settings":
            navigationDestination = .settings
            return true

        case "/tools":
            navigationDestination = .tools
            return true

        case "/memory":
            navigationDestination = .memory
            return true

        default:
            return false
        }
    }

    public func ensurePipelineFoldersExist(for workspace: Workspace) {
        guard workspace.isPipelineStagingEnabled else { return }
        let root = URL(fileURLWithPath: workspace.folderPath)
        let inputURL = root.appendingPathComponent(workspace.inputFolderPath.isEmpty ? "input" : workspace.inputFolderPath)
        let outputURL = root.appendingPathComponent(workspace.outputFolderPath.isEmpty ? "output" : workspace.outputFolderPath)
        
        try? FileManager.default.createDirectory(at: inputURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
    }

    public func ensureWorkspaceFolderExists(for workspace: Workspace) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: workspace.folderPath) {
            try? fm.createDirectory(atPath: workspace.folderPath, withIntermediateDirectories: true)
        }
        if workspace.isPipelineStagingEnabled {
            ensurePipelineFoldersExist(for: workspace)
        }
    }

    public func switchWorkspace(to workspaceId: String) {
        guard let target = workspaces.first(where: { $0.id == workspaceId }) else { return }
        self.activeWorkspaceId = target.id
        self.settings.defaultWorkspaceId = target.id
        self.persistence.saveSettings(self.settings)

        ensureWorkspaceFolderExists(for: target)

        // Automatically select the assigned agent if linked to this workspace
        if let assignedAgentId = target.assignedAgentId, agents.contains(where: { $0.id == assignedAgentId }) {
            self.selectedAgentId = assignedAgentId
        }

        // Switch to the most recent session for this workspace, or create one if none exist
        let activeWsSessions = sessions.filter { $0.workspaceId == target.id && !$0.isArchived }
        if let mostRecent = activeWsSessions.first {
            self.selectSession(mostRecent)
        } else {
            self.createNewSession(agentId: target.assignedAgentId ?? selectedAgentId)
        }

        showToast("Switched to '\(target.name)'")
    }

    /// Put text and optional attachments in the message box, after anything already typed.
    public func addToComposer(text: String, attachments: [MessageAttachment] = []) {
        if !text.isEmpty {
            composerText = composerText.isEmpty ? text : composerText + "\n\n" + text
        }
        composerAttachmentInbox.append(contentsOf: attachments)
    }

    /// Says what /compact did in the chat itself. The transcript you see is never shortened, so
    /// without this the command looks like it did nothing.
    func postCompactNote(_ text: String, sessionIndex idx: Int) {
        guard sessions.indices.contains(idx) else { return }
        sessions[idx].messages.append(ChatMessage(
            sessionId: sessions[idx].id,
            role: .assistant,
            content: text,
            agentName: "System Help",
            agentAvatar: "arrow.down.right.and.arrow.up.left",
            agentColor: "#8B5CF6"
        ))
        persistence.saveSessions(sessions)
    }

    public func showToast(_ message: String) {
        self.toastMessage = message
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            await MainActor.run {
                guard let self, self.toastMessage == message else { return }
                self.toastMessage = nil
            }
        }
    }
}
