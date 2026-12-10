import Foundation
import SwiftOpenWorkCore
import SwiftOpenWorkStorage

@MainActor
extension AgentTurn {
    // MARK: - Preparing the turn

    /// Show the empty bubble and record that the turn began.
    func announceStart() {
        onMessageUpdated(assistantMsg)

        AuditLog.shared.record(sessionId: session.id, event: "turn_start", fields: [
            "agent": baseAgent.name, "model": model.id, "provider": provider.id,
            "unattended": ToolApprovalManager.shared.isUnattended,
            "approval_level": PersistenceManager.shared.loadSettings().terminalSafetyLevel.rawValue,
            "prompt": AuditLog.scrubbed(lastPrompt),
        ])
        // ai-memory: capture this turn's prompt (opens the session on the first turn).
        AIMemoryHooks.shared.noteUserPrompt(
            sessionId: session.id, cwd: workspace.folderPath, prompt: lastPrompt)
    }

    /// Tools the loop itself relies on, kept whatever the agent's list says.
    nonisolated static let alwaysAvailableTools: Set<String> = [
        "recall_output", "tool_describe", "skill_load", "mcp_describe", "mcp_resources", "exit_plan_mode",
        "propose_team_memory", "search_team_memory",
    ]

    /// The tools an agent may be sent. An empty list means no restriction.
    nonisolated static func restrictToAllowlist(_ tools: [Tool], allowed: [String]) -> [Tool] {
        guard !allowed.isEmpty else { return tools }
        var names = Set(allowed.map { AgentRunner.canonicalToolName($0) })
        // An agent that may ask the user a question may also ask for a secret. Agents saved before
        // `request_secret` existed list `ask_user` but not it, and would never be offered it.
        if names.contains("ask_user") { names.insert("request_secret") }
        return tools.filter {
            alwaysAvailableTools.contains($0.name) || allowed.contains($0.id)
                || names.contains(AgentRunner.canonicalToolName($0.name))
        }
    }

    /// Tools mods registered. Not offered in plan mode, where nothing may change anything, nor in
    /// turns that answer from an inventory or run without tools.
    func addModTools() async {
        guard !inventoryPrompt, !groupToolless, !planModeActive else { return }
        for tool in await ModHost.shared.toolDefinitions() where !availableTools.contains(where: { $0.name == tool.name }) {
            availableTools.append(tool)
        }
    }

    /// The built-in tools that are switched on, and the MCP tools this agent may use.
    /// Computer control follows the agent's own switch, not its tool list. The model has to be able
    /// to see, or it would be clicking blind.
    func appendComputerTools() {
        guard agent.computerControl == true, model.supportsVision else { return }
        for tool in ComputerToolCatalog.tools where !availableTools.contains(where: { $0.name == tool.name }) {
            availableTools.append(tool)
        }
    }

    func loadTools() async {
        planModeActive = loadedSettings.planModeEnabled
        let allCatalogTools = PersistenceManager.shared.loadTools()
        availableTools = allCatalogTools.filter { $0.isEnabled }
        // Switching a tool off in Settings only hid it from the list. The dispatcher resolves
        // aliases and runs any name it is given, so a model that called it anyway — a weaker local
        // model, or a call written as text — got it. Enforced where the call would run.
        // A name counts only if no enabled tool shares its canonical form (`read_file` off must not
        // switch `file_read` off with it).
        disabledToolNames = Set(allCatalogTools.filter { !$0.isEnabled }.map { AgentRunner.canonicalToolName($0.name) })
            .subtracting(allCatalogTools.filter(\.isEnabled).map { AgentRunner.canonicalToolName($0.name) })
        _ = ToolSchemaCatalog.ensureParityTools(in: &availableTools)
        // The agent's own tool list. It was only applied to sub-agents and MCP tools, so a main
        // agent with 27 boxes ticked was still sent every built-in tool the workspace had on.
        availableTools = Self.restrictToAllowlist(availableTools, allowed: agent.allowedToolIds)
        if !loadedSettings.enableCodeMode { availableTools.removeAll { $0.name == "code_mode" } }
        appendComputerTools()

        // Casual / inventory turns must not wait on npx cold starts.
        casualChat = MCPClientManager.isCasualChatPrompt(lastPrompt)
        inventoryPrompt = MCPClientManager.isMCPInventoryPrompt(lastPrompt)
        let preferMCP = MCPClientManager.preferredServerIds(
            forPrompt: lastPrompt,
            servers: loadedSettings.mcpServers
        )
        let allMcpTools: [Tool]
        if groupToolless {
            // This speaker gets no tools, so waiting on MCP servers to warm would only delay it.
            allMcpTools = []
        } else if casualChat || inventoryPrompt {
            allMcpTools = await MCPClientManager.shared.cachedMcpToolDefs()
            await MCPClientManager.shared.warmAllInBackground()
        } else if !preferMCP.isEmpty {
            // Brief wait only for the servers the prompt actually needs — no status chip spam.
            allMcpTools = await MCPClientManager.shared.mcpToolDefs(
                preferServerIds: preferMCP,
                perServerTimeout: .seconds(8),
                overallTimeout: .seconds(6),
                blockForWarm: true
            )
        } else {
            // Cache-first: never stall the bubble on every enabled npx server.
            allMcpTools = await MCPClientManager.shared.mcpToolDefs(
                preferServerIds: preferMCP,
                perServerTimeout: .seconds(8),
                overallTimeout: .seconds(6),
                blockForWarm: false
            )
        }



        // Servers are enabled globally; the agent's own list decides which of them it is offered.
        mcpTools = allMcpTools.filter {
            SubAgentExecutor.agentAllowsMCP(toolId: $0.id, toolName: $0.name, agent: agent, settings: loadedSettings)
        }
    }

    /// What the prompt says about MCP, and whether MCP schemas are sent now or on request.
    func describeMCPTools() async {
mcpPromptSummary = ""
        var deferMCPSchemas = false
        if inventoryPrompt {
            // Inventory: compact status only — no tool dump, no tool calling.
            let reports = await MCPClientManager.shared.mcpStatusReports(probe: false)
            let liveLines = reports.map { r -> String in
                let state: String
                if !r.enabled { state = "disabled" }
                else if r.connected { state = "connected (\(r.toolCount) tools)" }
                else if let err = r.error { state = "error: \(err)" }
                else { state = "not connected yet" }
                return "| \(r.name) | `\(r.id)` | \(r.transport) | \(state) |"
            }
            mcpPromptSummary = """

            ### MCP inventory (answer from this only)
            | Server | ID | Transport | Status |
            |--------|----|-----------|--------|
            \(liveLines.isEmpty ? "| _(none configured)_ | | | |" : liveLines.joined(separator: "\n"))

            INVENTORY MODE: Reply with one short markdown table of the servers above. \
            Do not call tools. Do not narrate your plan. Do not invent servers.
            """
            availableTools = []
        } else if !mcpTools.isEmpty {
            if let resources = ToolSchemaCatalog.parityDefaults.first(where: { $0.name == "mcp_resources" }),
               !availableTools.contains(where: { $0.name == resources.name }) {
                availableTools.append(resources)
            }
            deferMCPSchemas = MCPToolSearch.shouldDefer(tools: mcpTools)
            if !deferMCPSchemas {
                for t in mcpTools {
                    if !availableTools.contains(where: { $0.id == t.id || $0.name == t.name }) {
                        availableTools.append(t)
                    }
                }
            }
            if deferMCPSchemas {
                let listing = MCPToolSearch.listing(tools: mcpTools) { serverId in
                    loadedSettings.mcpServers.first(where: { $0.id == serverId })?.name ?? serverId
                }
                mcpPromptSummary = """

                ### MCP tools (\(mcpTools.count) live) — schemas not loaded
                \(listing)
                Call `mcp_describe` with a tool name or a few keywords to load the schemas you need; the tools it returns are then callable directly as `mcp__SERVER_ID__TOOL_NAME`. Do not guess parameters for a tool you have not described.
                """
            }
            // Compact listing — avoid dumping every tool schema twice into the prompt.
            if !deferMCPSchemas {
                let byServer = Dictionary(grouping: mcpTools) { tool -> String in
                    MCPNamespacedTool.parse(tool.name)?.serverId ?? "mcp"
                }
                let lines = byServer.map { serverId, tools -> String in
                    let serverName = loadedSettings.mcpServers.first(where: { $0.id == serverId })?.name ?? serverId
                    let leafNames = tools.compactMap { MCPNamespacedTool.parse($0.name)?.toolName ?? $0.name }
                        .sorted()
                    let shown = leafNames.prefix(10).joined(separator: ", ")
                    let more = leafNames.count > 10 ? " (+\(leafNames.count - 10) more)" : ""
                    return "- **\(serverName)** (`\(serverId)`): \(shown)\(more)"
                }.sorted()
                mcpPromptSummary = """

                ### MCP tools (\(mcpTools.count) live) — call as `mcp__SERVER_ID__TOOL_NAME`
                \(lines.joined(separator: "\n"))
                Prefer native tool calls. Do not narrate before calling. Servers that expose only `get_tool_definitions` and `call_tool_by_name` need the catalog listed first; their catalog tools then become directly callable.
                """
            }
            // What each connected server says about its own tools.
            let serverIds = Set(mcpTools.compactMap { MCPNamespacedTool.parse($0.name)?.serverId })
            let serverNames = Dictionary(loadedSettings.mcpServers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            let instructions = await MCPClientManager.shared.serverInstructions(for: serverIds, names: serverNames)
            mcpPromptSummary += MCPServerInstructions.block(instructions)
        } else if !casualChat && !loadedSettings.mcpServers.filter(\.isEnabled).isEmpty {
            mcpPromptSummary = """

            ### MCP
            Enabled servers are still warming. Use built-in tools; do not invent MCP tool names.
            """
        }
    }

    /// Cut the tool list down to what this turn may use: plan mode, group turns, deferred
    /// built-ins, and the agent tools this agent is allowed.
    func trimToolsForThisTurn() {
        if planModeActive && !inventoryPrompt {
            availableTools = AgentRunner.filterToolsForPlanMode(availableTools)
        }
        if groupToolless { availableTools = [] }

        // Offer the agent tools only to an agent allowed to use them, so the model is not handed
        // a tool whose every call is refused.
        canDelegate = !groupToolless
            && AgentRunner.subAgentSpawningAllowed(agent: agent, settings: loadedSettings)
            && AgentRunContext.depthLimit(for: agent, settings: loadedSettings) >= 1
        // Specialised built-ins are listed by name and loaded on request; see `BuiltInToolSearch`.
        // Skipped when there are no tools to speak of (inventory, group turns) and in plan mode,
        // where the list is already cut down.
        deferredBuiltIns = []
        if !inventoryPrompt && !groupToolless && !planModeActive {
            // A small local model gets a shorter list up front; see `usesCompactProfile`.
            let compact = BuiltInToolSearch.usesCompactProfile(providerType: provider.type, contextWindow: model.contextWindow)
            // A small local model keeps its short list; everyone else keeps what an earlier turn
            // of this chat loaded, so the tools sent do not change with the wording of a message.
            let sticky = compact ? [] : BuiltInToolSearch.LoadedInChat.shared.names(for: session.id)
            let split = BuiltInToolSearch.partition(availableTools, prompt: lastPrompt, alreadyLoaded: sticky, compact: compact)
            availableTools = split.loaded
            deferredBuiltIns = split.deferred
            if !compact {
                BuiltInToolSearch.LoadedInChat.shared.record(
                    split.loaded.map(\.name).filter { BuiltInToolSearch.deferrable.contains($0) }, for: session.id)
            }
        }
        let skillsOffered = !inventoryPrompt && !groupToolless
        availableTools.removeAll { tool in
            (tool.name == "tool_describe" && deferredBuiltIns.isEmpty)
                || (tool.name == "skill_load" && !skillsOffered)
                || (tool.name == "agent_spawn" && !canDelegate)
                || (tool.name == "agent_message" && !agent.canCommunicateWithOthers)
                // Team notes belong to a department; an agent in General has none to propose to.
                || ((tool.name == "propose_team_memory" || tool.name == "search_team_memory")
                    && (inventoryPrompt || teamState.department(of: baseAgent.id).isEmpty))
        }
        teamSection = (inventoryPrompt || !canDelegate)
            ? ""
            : AgentRunner.teamPromptSection(
                agent: agent, allAgents: allAgents, provider: provider,
                departmentTeam: TeamMapLogic.departmentTeam(for: baseAgent, agents: allAgents, state: teamState),
                budget: (steps: max(1, loadedSettings.subAgentStepBudget), minutes: max(1, loadedSettings.subAgentTimeoutMinutes))
            )
    }

    /// The repository's own instructions and skills, and where the agent is working.
    func loadProjectContext() async {
        // Undo is scoped to one turn, so the window opens here rather than at session start.
        if group?.startsTurn ?? true {
            await FileCheckpointStore.shared.beginTurn(label: session.id, session: session.id)
        }
        if let notice = group?.notice { accumulator.appendNotice(notice) }
        if let notice = routingNotice { accumulator.appendNotice(notice) }

        // Standing rules that live in the repository itself.
        // Only once the person has seen what the project carries; see `ProjectTrust`.
        let projectMayInstruct = ProjectTrust.mayLoad(workspaceRoot: workspace.folderPath)
        if !projectMayInstruct, case .needsReview(let found) = ProjectTrust.state(workspaceRoot: workspace.folderPath) {
            accumulator.appendNotice("Not reading \(found.summary) from this project until you review it.")
        }
        instructionsSection = (inventoryPrompt || !projectMayInstruct)
            ? ""
            : ProjectInstructions.promptBlock(ProjectInstructions.load(folderPath: workspace.folderPath))

        // Where the agent actually is. Without this it guesses paths and build commands every turn.
        workspaceSnapshot = inventoryPrompt ? nil : WorkspaceContext.snapshot(folderPath: workspace.folderPath)
        workspaceSection = workspaceSnapshot.map { WorkspaceContext.promptBlock($0, includeGit: false) } ?? ""

        let enabledSkills = PersistenceManager.shared.loadSkills().filter { $0.isEnabled && $0.isAllowed(by: agent.allowedSkillIds) }
        skillsSection = ""
        // Skip skills dump on inventory — it only encourages digression.
        if !enabledSkills.isEmpty && !inventoryPrompt {
            let skillLines = enabledSkills.map { skill -> String in
                // Index only: the description says when to use it; the body loads on demand through `skill_load`.
                let description = skill.description.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                let body = skill.content.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                let preview = description.isEmpty ? String(body.prefix(120)) : String(description.prefix(200))
                return "- **\(skill.name)**: \(preview)"
            }
            skillsSection = """

            ### Active Skills
            Only each skill's description is shown. Call `skill_load` with a skill's name to read its full instructions before following it.
            \(skillLines.joined(separator: "\n"))
            """
        }

        // Skills that ship with the repository itself. Read from disk every turn, so editing one
        // takes effect on the next message without an import step.
        if !inventoryPrompt && projectMayInstruct {
            skillsSection += ProjectSkills.promptBlock(
                ProjectSkills.load(workspacePath: workspace.folderPath)
                    .filter { $0.isAllowed(by: agent.allowedSkillIds) }
            )
        }

        // Skills the user installed once for every project (`~/.agents/skills`, `~/.claude/skills`).
        // Not behind the workspace trust gate: they are the user's own, not the repository's.
        if !inventoryPrompt {
            skillsSection += ProjectSkills.globalPromptBlock(
                ProjectSkills.loadGlobal().filter { $0.isAllowed(by: agent.allowedSkillIds) }
            )
        }
    }

    /// The messages the model will read. Returns false when a hook refused the person's message.
    func prepareTranscript() async -> Bool {
        // Continue from the transcript the model saw last turn, so the local engine's cache
        // extends it instead of re-reading the whole conversation (see `Session.modelHistory`).
        workingMessages = group.map {
            GroupChat.flatten(session.messages, speakerId: baseAgent.id, names: $0.names)
        } ?? session.modelHistory()
        // What the person asked for this turn. The transcript is the whole session, so compaction
        // must be told which request is current or it keeps only the session's first one.
        currentRequestId = workingMessages.last(where: ContextCompactor.isPersonRequest)?.id

        // A bare "Continue" carries no task, and after an agent or model switch the new model has
        // no memory of one: restate the last real request and the open todos so it resumes that
        // work instead of inventing its own.
        if AutoContinuePolicy.isContinuePrompt(lastPrompt),
           let task = session.messages.last(where: { $0.role == .user && !AutoContinuePolicy.isContinuePrompt($0.content) && $0.content.count > 40 }) {
            var note = "[System]: You are resuming interrupted work. The user's task, which you must finish (do not start a different one):\n"
                + String(task.content.prefix(4000))
            let open = session.todos.filter { $0.status != .done }
            if !open.isEmpty {
                note += "\nOpen todos:\n" + open.map { "- [\($0.status.rawValue)] \($0.content)" }.joined(separator: "\n")
            }
            if !session.pinnedFacts.isEmpty {
                note += "\nPinned facts:\n" + session.pinnedFacts.prefix(20).map { "- \($0)" }.joined(separator: "\n")
            }
            // What the interrupted turn already did, so a resume does not re-explore from scratch.
            // Each repeated step re-sends the whole context, so re-reading is the costly mistake.
            let done = session.messages.reversed()
                .first(where: { $0.role == .assistant && !$0.toolCalls.isEmpty })?
                .toolCalls.suffix(30).map { call -> String in
                    let args = call.argumentsJson.replacingOccurrences(of: "\n", with: " ")
                    return "- \(call.toolName) \(args.prefix(100))"
                } ?? []
            if !done.isEmpty {
                note += "\nAlready done in the interrupted turn (do not repeat these reads or listings; use what you already learned):\n"
                    + done.joined(separator: "\n")
            }
            workingMessages.append(ChatMessage(sessionId: session.id, role: .user, content: note))
        }

        // UserPromptSubmit hooks: a hook may refuse the message or hand the model context for it.
        // The context rides as a "[System]:" note, which is dropped from the saved transcript like
        // the loop's other steering, so it is re-derived each turn rather than replayed.
        let promptHooks = await ToolHooks.run(
            .userPromptSubmit, input: ["prompt": lastPrompt],
            workspaceRoot: workspace.folderPath, sessionId: session.id
        )
        for notice in promptHooks.notices { accumulator.appendNotice(notice) }
        if let reason = promptHooks.blockReason {
            accumulator.setHalt(reason: "hook", text: "A hook blocked this message: \(reason)")
            return false
        }
        // Mods see the message too: one may rewrite what the model is sent (the saved chat keeps
        // what was typed) or take the message for itself.
        switch await ModHost.shared.promptSubmit(lastPrompt) {
        case .drop(let message):
            accumulator.setHalt(reason: "mod", text: message.isEmpty ? "A mod took this message." : message)
            return false
        case .text(let changed):
            if changed != lastPrompt, let index = workingMessages.lastIndex(where: { $0.role == .user && $0.content == lastPrompt }) {
                workingMessages[index].content = changed
            }
        }
        if !promptHooks.context.isEmpty {
            workingMessages.append(ChatMessage(
                sessionId: session.id, role: .user,
                content: "[System]: Context from the user's hooks for this message:\n" + promptHooks.context.joined(separator: "\n")
            ))
        }
        return true
    }

    func buildSystemPrompt() async {
        // ai-memory: a pending "where we left off" handoff, served once per session and kept for
        // its later turns. Empty when there is none or ai-memory is not running.
        let handoffSection = await AIMemoryHooks.shared
            .handoff(sessionId: session.id, cwd: workspace.folderPath)
            .map { "\n\($0)\n" } ?? ""

        // System prompt with modern tool-calling instructions (supports both native API tools & markdown ReAct schemas)
        // What this agent actually has: a fixed list named Gmail, Calendar and write tools even when
        // they were switched off or plan mode had removed them, and the model called them anyway.
        let builtInToolList = availableTools
            .map(\.name)
            .filter { !MCPNamespacedTool.isNamespaced($0) }
            .sorted()
            .joined(separator: ", ")
        let stablePromptBase: String
        if inventoryPrompt {
            stablePromptBase = """
            \(agent.systemPrompt)
            \(mcpPromptSummary)

            Be concise. No tool calls. No planning narration. Answer with one short table only.
            """
        } else if groupToolless {
            // No tool list here: a model told it has tools it does not have writes the calls out
            // as text, and then the room reads a wall of pseudo-JSON from an agent that was only
            // asked its opinion.
            stablePromptBase = """
            \(agent.systemPrompt)
            \(workspaceSection)
            \(instructionsSection)
            \(departmentSection)

            Reply in prose only, without tool calls. Do not comment on tools or say that you cannot run them.
            """
        } else {
            stablePromptBase = """
            \(agent.systemPrompt)
            \(workspaceSection)
            \(instructionsSection)
            \(departmentSection)

            You are an advanced, fully autonomous coding, systems, and research agent.
            Built-in tools (prefer native function/tool calling): \(builtInToolList)
            terminal_command/run_command: interactive:true for commands that prompt (answer them with send_input).
            \(mcpPromptSummary)
            \(BuiltInToolSearch.promptSection(deferredBuiltIns))
            \(CodeModePolicy.promptHint(offered: availableTools.contains { $0.name == "code_mode" }))
            \(skillsSection)
            \(teamSection)

            CRITICAL:
            Stay in scope: do what was asked and no more. Do not refactor, rename, reformat or fix
            unrelated code, and do not add files, tests, docs or dependencies that were not asked for;
            mention anything else worth doing in one line. When you say you are done, say what you
            actually ran and what it returned.
            0. When you change code: locate it with grep/glob rather than guessing, then verify with
               build_project (and run_tests when behaviour changed) before saying it is done. A
               compiler error is yours to fix, not to report. If an edit goes wrong, revert_changes
               undoes everything this turn touched.
               For a web UI, compiling is not seeing: start it once with preview_start, then run
               preview_check after each change and fix what its console errors and screenshot show.
               Never start a dev server with terminal_command — it is killed after two minutes.
               Before changing a function's signature or behaviour, find_references shows every
               caller; code_diagnostics checks one edited file in seconds.
            Editing well is most of the job:
               - Read the region immediately before you edit it; file_read prefixes every line with
                 its number and a tab — that prefix is not part of the file, so leave it out of
                 old_string.
               - Keep old_string short (2-6 lines) but unique, copied exactly from what you just read.
                 Use multi_edit for several changes to one file, and file_write only for new files
                 or full rewrites.
               - If an edit fails, the error says where your old_string stopped matching. Re-read that
                 region and copy it — do not retry variations from memory, and do not guess line
                 numbers.
               - If the same error survives two attempts, stop patching. Re-read the error and the
                 surrounding code, and change approach.
               - Swift: "the compiler is unable to type-check this expression in reasonable time"
                 means one expression is too complex. Break it into separate `let` values with
                 explicit types; do not restructure the code around it.
            0b. Before a change that touches more than one file, write a plan of at most three lines:
               the files you expect to change and why. Explore only what that plan needs; do not
               search docs, changelogs or telemetry unless the task is about them. If the
               project's build/test commands are listed above, use them — do not try other
               runners to find out which works. Check AGENTS.md or a build-and-test skill first.
            1. Do not narrate ("I will check…" / "Let me…"). Call the tool immediately, then answer.
               A file_read returns at least 200 lines and accepts `ranges` (["10-60","300-380"]):
               read the whole region you need in one call, not in small slices.
               Every tool round re-sends the whole conversation, so rounds are the expensive part:
               when several calls do not depend on each other (reading five files, listing two
               folders, grep plus git_status), issue them all in ONE response instead of one per
               round. Never re-read a file or re-list a folder you already have.
            2. Prefer native tool calls. Markdown fallback only if needed:
            ```tool_call
            {"tool": "file_list", "parameters": {"path": "."}}
            ```
            3. After tools finish, give one clear concise report — no repeated self-talk.
            \(planModeActive ? "\n5. PLAN MODE: do not mutate files or run shell. Propose a plan, then `exit_plan_mode` after approval." : "")
            """
        }
        // What changes between turns goes after the cache boundary.
        // Saved facts change between turns (and mid-session), so they sit after the cache boundary.
        let recalled = (inventoryPrompt || groupToolless || casualChat) ? nil : await recallFromHindsight()
        let memorySection = (inventoryPrompt || groupToolless) ? "" : MemoryPrompt.promptBlock(
            items: MemoryPrompt.relevant(PersistenceManager.shared.loadMemories(), workspaceId: workspace.id),
            projectFile: ProjectTrust.mayLoad(workspaceRoot: workspace.folderPath)
                ? MemoryPrompt.projectFile(workspaceRoot: workspace.folderPath) : nil,
            recalled: recalled
        )
        let modSections = inventoryPrompt || groupToolless ? [] : await ModHost.shared.promptCompose(model: model.id)
        // Asked about mods: say where they go and how they are written, so the agent does not
        // reach for Claude Code's folders or commands. It depends on the message, so it goes after
        // the cache boundary: in the stable part, one mention of "mod" would rewrite the cached
        // system prompt.
        let modGuide = (!inventoryPrompt && !groupToolless
            && lastPrompt.range(of: #"\bmods?\b"#, options: [.regularExpression, .caseInsensitive]) != nil)
            ? ModAuthoring.agentGuide : ""
        let stablePrompt = modSections.isEmpty ? stablePromptBase : stablePromptBase + "\n\n" + modSections.joined(separator: "\n\n")
        let volatilePrompt = [workspaceSnapshot.map { WorkspaceContext.gitLine($0) } ?? "", memorySection, handoffSection, modGuide]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
        systemPromptWithTools = PromptCache.join(stable: stablePrompt, volatile: volatilePrompt)

        // What every round of this turn re-sends before the conversation starts, in characters
        // (about four to a token). Written to the audit log so a heavy turn can be traced to a
        // section instead of guessed at.
        AuditLog.shared.record(sessionId: session.id, event: "prompt_breakdown", fields: [
            "system_chars": systemPromptWithTools.count,
            "agent_prompt_chars": agent.systemPrompt.count,
            "workspace_chars": workspaceSection.count,
            "instructions_chars": instructionsSection.count,
            "skills_chars": skillsSection.count,
            "mcp_summary_chars": mcpPromptSummary.count,
            "team_chars": teamSection.count,
            "memory_chars": memorySection.count,
            "tool_count": availableTools.count,
            "tool_schema_chars": availableTools.reduce(0) { $0 + $1.description.count + $1.parametersJsonSchema.count + $1.name.count },
        ])
    }
}
