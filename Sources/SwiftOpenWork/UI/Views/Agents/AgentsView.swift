import SwiftUI
import SwiftOpenWorkCore
import SwiftOpenWorkEngine
import SwiftOpenWorkStorage

public struct AgentsView: View {
    @ObservedObject var appState: AppState
    @State private var showingAddAgent = false
    @State private var showingTemplates = false
    /// Set by the template picker; opened in the editor once the picker has finished dismissing,
    /// since one sheet cannot present another while it is still on screen.
    @State private var pendingTemplateAgent: Agent? = nil
    @State private var editingAgent: Agent? = nil
    @State private var selectedTab: String = "list" // list, collaboration
    /// Department tab shown in the list; "" is General.
    @State private var selectedDepartment: String = ""

    // Collaboration room state
    @State private var collaborationGoal: String = "Architect and review a high-throughput Swift async actor pipeline."
    @State private var isCollaborating: Bool = false
    @State private var collaborationLog: [String] = []

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header Bar
            headerBar

            Divider()
                .background(ThemeColors.border(for: appState.settings.theme))

            // Mode Selector: Agents Inventory vs Multi-Agent Collaboration Room.
            // `enableAgentCollaborationRoom` is what this segment is for; it was stored, had a
            // toggle in Advanced Settings, and gated nothing.
            if appState.settings.enableAgentCollaborationRoom {
                Picker("", selection: $selectedTab) {
                    Text("AI Agents & Sub-Agents").tag("list")
                    Text("Multi-Agent Collaboration Room").tag("collaboration")
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            if selectedTab == "list" || !appState.settings.enableAgentCollaborationRoom {
                agentsListContent
            } else {
                collaborationRoomContent
            }
        }
        .background(ThemeColors.bg(for: appState.settings.theme))
        .sheet(isPresented: $showingAddAgent) {
            // Seeded from Settings' defaults. They existed but nothing read them, so a user who
            // set a default temperature got 0.7 anyway and had no way to tell.
            agentEditModal(agent: newAgentWithBaseline(Agent(
                name: "New Agent",
                role: "Specialist",
                temperature: appState.settings.defaultTemperature,
                maxTokens: appState.settings.defaultMaxTokens,
                reasoningEffort: appState.settings.defaultReasoningEffort
            )))
        }
        .sheet(isPresented: $showingTemplates, onDismiss: {
            if let agent = pendingTemplateAgent {
                pendingTemplateAgent = nil
                editingAgent = agent
            }
        }) {
            AgentTemplatePicker(theme: appState.settings.theme, accent: appState.settings.accentColor) { template in
                pendingTemplateAgent = newAgentWithBaseline(template.makeAgent(
                    temperature: appState.settings.defaultTemperature,
                    maxTokens: appState.settings.defaultMaxTokens,
                    reasoningEffort: appState.settings.defaultReasoningEffort
                ))
                showingTemplates = false
            }
        }
        .sheet(item: $editingAgent) { agent in
            agentEditModal(agent: agent)
        }
    }

    /// A new agent starts from the least-privilege baseline (read-only tools, Hindsight recall and
    /// retain, one skill) rather than an empty allowlist, which would mean every tool. The editor
    /// opens on it, so the user widens or narrows it before saving.
    private func newAgentWithBaseline(_ agent: Agent) -> Agent {
        var agent = agent
        AgentRoleProfiles.applyNewAgentBaseline(to: &agent)
        return agent
    }

    // MARK: - Header Bar
    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("AI Agents Hub")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(ThemeColors.textPrimary(for: appState.settings.theme))
                Text("Manage autonomous agents, sub-agent hierarchies, and communication permissions")
                    .font(.system(size: 11))
                    .foregroundColor(ThemeColors.textSecondary(for: appState.settings.theme))
            }

            Spacer()

            Menu {
                Button("Reapply Built-in Role Tools") {
                    appState.applyToolTemplate(.builtIn)
                }
                Button("Export Current Tools…") { exportToolTemplate() }
                Button("Load Tools Template…") { importToolTemplate() }
            } label: {
                Label("Role Tools", systemImage: "wrench.and.screwdriver")
                    .font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.borderedButton)
            .fixedSize()

            Button {
                showingTemplates = true
            } label: {
                Label("From Template", systemImage: "square.grid.2x2")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)

            Button {
                showingAddAgent = true
            } label: {
                Label("Create Agent", systemImage: "plus")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(ThemeColors.accent(for: appState.settings.accentColor))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(ThemeColors.sidebarBg(for: appState.settings.theme))
    }

    // MARK: - Agents List Content
    private var agentsListContent: some View {
        let sections = appState.teamSections
        // A department that was deleted or emptied while selected falls back to the first tab.
        let current = sections.first { $0.key == selectedDepartment } ?? sections.first
        return VStack(spacing: 0) {
            if sections.count > 1 {
                departmentTabs(sections, current: current?.key)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320, maximum: 420), spacing: 14)], spacing: 14) {
                    ForEach(sections.count > 1 ? (current?.allAgents ?? []) : appState.agents) { agent in
                        agentCard(agent: agent)
                    }
                }
                .padding(16)
            }
        }
    }

    /// One tab per department; agents outside any department are under "General".
    private func departmentTabs(_ sections: [TeamMapSection], current: String?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(sections) { section in
                    let selected = section.key == current
                    Button { selectedDepartment = section.key } label: {
                        Text("\(appState.departmentLabel(section.key)) (\(section.count))")
                            .font(.system(size: 12, weight: selected ? .semibold : .regular))
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .foregroundColor(selected ? .white : ThemeColors.textSecondary(for: appState.settings.theme))
                            .background(Capsule().fill(selected ? ThemeColors.accent(for: appState.settings.accentColor) : ThemeColors.cardBg(for: appState.settings.theme)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
    }

    private func agentCard(agent: Agent) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: agent.avatar)
                    .font(.system(size: 18))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Color(hex: agent.color))
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.name)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(ThemeColors.textPrimary(for: appState.settings.theme))

                        if agent.isLeadAgent {
                            Text("LEAD")
                                .font(.system(size: 8.5, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(ThemeColors.accent(for: appState.settings.accentColor).opacity(0.2))
                                .foregroundColor(ThemeColors.accent(for: appState.settings.accentColor))
                                .cornerRadius(4)
                        }
                    }

                    Text(agent.role)
                        .font(.system(size: 11))
                        .foregroundColor(ThemeColors.textSecondary(for: appState.settings.theme))
                }

                Spacer()

                Menu {
                    Button("Set as Active Agent") {
                        appState.setActiveAgent(agent.id)
                        appState.showToast("\(agent.name) is now active")
                    }
                    Button("Start New Chat with Agent") {
                        appState.createNewSession(agentId: agent.id)
                    }
                    Button("Edit Agent...") {
                        editingAgent = agent
                    }
                    if !agent.isBuiltIn {
                        Divider()
                        Button("Delete Agent", role: .destructive) {
                            appState.deleteAgent(agent)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13))
                        .foregroundColor(ThemeColors.textSecondary(for: appState.settings.theme))
                }
                .menuStyle(.borderlessButton)
            }

            Text(agent.description)
                .font(.system(size: 11.5))
                .foregroundColor(ThemeColors.textSecondary(for: appState.settings.theme))
                .lineLimit(2)

            Divider()
                .background(ThemeColors.border(for: appState.settings.theme))

            // Sub-Agents & Capabilities row
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "person.2.circle.fill")
                        .font(.system(size: 10))
                    Text(agent.canSpawnSubAgents ? "Can spawn sub-agents (\(agent.subAgentIds.count))" : "Sub-agent only")
                        .font(.system(size: 10))
                }
                .foregroundColor(ThemeColors.textSecondary(for: appState.settings.theme))

                Spacer()

                HStack(spacing: 4) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 10))
                    Text("\(agent.allowedToolIds.count) tools")
                        .font(.system(size: 10))
                }
                .foregroundColor(ThemeColors.textSecondary(for: appState.settings.theme))
            }
        }
        .padding(14)
        .background(ThemeColors.cardBg(for: appState.settings.theme))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(agent.id == appState.selectedAgentId ? ThemeColors.accent(for: appState.settings.accentColor) : ThemeColors.border(for: appState.settings.theme), lineWidth: 1)
        )
        .cornerRadius(10)
    }

    // MARK: - Multi-Agent Collaboration Room
    private var collaborationRoomContent: some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Collaborative Problem Solving")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ThemeColors.textPrimary(for: appState.settings.theme))

                HStack {
                    TextField("Enter high-level objective for agent collaboration...", text: $collaborationGoal)
                        .textFieldStyle(.roundedBorder)

                    Button {
                        startCollaboration()
                    } label: {
                        HStack(spacing: 4) {
                            if isCollaborating {
                                ProgressView().scaleEffect(0.5)
                            } else {
                                Image(systemName: "play.fill")
                            }
                            Text(isCollaborating ? "Collaborating..." : "Start Collaboration")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ThemeColors.accent(for: appState.settings.accentColor))
                    .disabled(isCollaborating || collaborationGoal.isEmpty)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            // Timeline & Message Output
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if collaborationLog.isEmpty {
                        Text("Start a plan → draft → review roundtable with the lead agent's team. Text only; nothing is written to disk.")
                            .font(.system(size: 12))
                            .foregroundColor(ThemeColors.textSecondary(for: appState.settings.theme))
                            .padding(.vertical, 30)
                            .frame(maxWidth: .infinity)
                    } else {
                        ForEach(Array(collaborationLog.enumerated()), id: \.offset) { _, log in
                            Text(LocalizedStringKey(log))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(ThemeColors.textPrimary(for: appState.settings.theme))
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(ThemeColors.cardBg(for: appState.settings.theme))
                                .cornerRadius(6)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    /// A plan → draft → review roundtable with the lead agent's own team. Text only.
    ///
    /// This used to fill in for the agents. When a model returned nothing it showed a hardcoded
    /// plan, a hardcoded `actor PipelineManager`, and a review reading "✅ Verified: Strict actor
    /// isolation preserved. No race conditions detected. Ready for merge." — then "Team Consensus
    /// Reached. Objective complete." whatever had happened. And a model that did answer could
    /// still read as empty: chunks were applied on later main-actor hops, so the text was read
    /// before they landed and the fabricated fallback was shown instead of the real reply. It also
    /// picked agents by hardcoded id, falling back to whichever agent happened to be first.
    ///
    /// Now each step shows what that agent actually said, a failure stops the roundtable and says
    /// why, and the team comes from the lead agent's configuration.
    private func startCollaboration() {
        isCollaborating = true
        collaborationLog.removeAll()

        let goal = collaborationGoal
        Task { @MainActor in
            defer { isCollaborating = false }

            let lead = appState.currentAgent.subAgentIds.isEmpty
                ? (appState.agents.first(where: { $0.isLeadAgent && !$0.subAgentIds.isEmpty }) ?? appState.currentAgent)
                : appState.currentAgent
            let team = lead.subAgentIds.compactMap { id in appState.agents.first { $0.id == id } }
            func matches(_ agent: Agent, _ words: [String]) -> Bool {
                let text = (agent.role + " " + agent.name).lowercased()
                return words.contains { text.contains($0) }
            }
            guard let implementer = team.first(where: { matches($0, ["engineer", "coder", "develop"]) }) ?? team.first else {
                collaborationLog.append("❌ \(lead.name) has no team. Add sub-agents to it in AI Agents, then start again.")
                return
            }
            let reviewer = team.first { $0.id != implementer.id && matches($0, ["review", "critic", "quality"]) }

            collaborationLog.append("🚀 Roundtable for: \"\(goal)\" — \(lead.name) plans, \(implementer.name) drafts\(reviewer.map { ", \($0.name) reviews" } ?? ""). Text only: nothing is written to disk.")

            let parent = AgentRunContext.Frame(provider: appState.currentProvider, model: appState.currentModel, depth: 0)

            @MainActor func step(_ agent: Agent, _ prompt: String) async -> String? {
                guard let choice = AgentRunContext.subAgentModel(
                    for: agent, parent: parent, providers: appState.providers, settings: appState.settings
                ) else {
                    collaborationLog.append("❌ No usable model for \(agent.name).")
                    return nil
                }
                if let note = choice.note { collaborationLog.append("ℹ️ \(note)") }
                // Appended synchronously from the stream callback, so the full reply is there the
                // moment the stream returns.
                let box = ConcurrentTextBox()
                do {
                    try await ProviderRouter.shared.stream(
                        provider: choice.provider,
                        model: choice.model,
                        systemPrompt: agent.systemPrompt,
                        messages: [ChatMessage(sessionId: "collab", role: .user, content: prompt)],
                        temperature: agent.temperature,
                        maxTokens: max(agent.maxTokens, 1024),
                        reasoningEffort: .low
                    ) { chunk in
                        if !chunk.deltaText.isEmpty { box.append(chunk.deltaText) }
                    }
                } catch {
                    collaborationLog.append("❌ \(agent.name) failed: \(error.localizedDescription)")
                    return nil
                }
                let text = AssistantContentSanitizer.splitThinking(from: box.text).visible
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    collaborationLog.append("❌ \(agent.name) returned nothing. The roundtable stopped here.")
                    return nil
                }
                return text
            }

            collaborationLog.append("🧠 [\(lead.name)] Planning…")
            guard let plan = await step(lead, "Write a short, structured implementation plan (at most five points) for: \(goal)") else { return }
            collaborationLog.append("📋 [\(lead.name) — plan]\n\(plan)")

            collaborationLog.append("💻 [\(implementer.name)] Drafting…")
            guard let draft = await step(implementer, "Objective: \(goal)\n\nDraft the core implementation for this plan:\n\(plan)") else { return }
            collaborationLog.append("💻 [\(implementer.name) — draft]\n\(draft)")

            if let reviewer {
                collaborationLog.append("🔍 [\(reviewer.name)] Reviewing…")
                guard let review = await step(reviewer, "Objective: \(goal)\n\nReview this draft against the plan. List concrete problems first; do not approve what you have not checked.\n\nPlan:\n\(plan)\n\nDraft:\n\(draft)") else { return }
                collaborationLog.append("🔍 [\(reviewer.name) — review]\n\(review)")
            } else {
                collaborationLog.append("ℹ️ No reviewer on \(lead.name)'s team, so the draft was not reviewed.")
            }

            collaborationLog.append("Done. This was a text roundtable — no files were changed. To have agents do the work, give the objective to \(lead.name) in Chat; it delegates to its team with real tools.")
        }
    }

    // MARK: - Agent Edit Modal
    private func agentEditModal(agent: Agent) -> some View {
        AgentEditModalView(agent: agent, appState: appState) { updated in
            appState.saveAgent(updated)
            editingAgent = nil
            showingAddAgent = false
        } onCancel: {
            editingAgent = nil
            showingAddAgent = false
        }
    }
}

public struct AgentEditModalView: View {
    @State var draft: Agent
    @ObservedObject var appState: AppState
    var onSave: (Agent) -> Void
    var onCancel: () -> Void
    /// Headings the person has opened, comma separated and kept between launches. Every heading starts collapsed:
    /// "identity", "persona", "hierarchy", "tools", "mcp", "mcp:<server id>", "skills", "llm".
    @AppStorage("agentEditor.openSections") private var openSections = ""

    private var expandedSections: Set<String> { Set(openSections.split(separator: ",").map(String.init)) }

    private func isExpanded(_ key: String) -> Bool { expandedSections.contains(key) }

    private func toggleSection(_ key: String) {
        var open = expandedSections
        if open.remove(key) == nil { open.insert(key) }
        openSections = open.sorted().joined(separator: ",")
    }

    private func collapsibleHeading(_ title: String, key: String, font: Font) -> some View {
        Button { toggleSection(key) } label: {
            HStack(spacing: 4) {
                Image(systemName: isExpanded(key) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 10)
                Text(title).font(font)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private let availableAvatars = [
        "sparkles", "brain.head.profile", "chevron.left.forwardslash.chevron.right",
        "checkmark.shield.fill", "square.3.layers.3d.down.right", "terminal.fill",
        "wrench.and.screwdriver.fill", "cpu", "globe", "folder.badge.gearshape"
    ]

    private let availableColors = [
        "#8B5CF6", "#3B82F6", "#10B981", "#F59E0B", "#EC4899", "#06B6D4", "#EF4444"
    ]

    public init(agent: Agent, appState: AppState, onSave: @escaping (Agent) -> Void, onCancel: @escaping () -> Void) {
        self._draft = State(initialValue: agent)
        self.appState = appState
        self.onSave = onSave
        self.onCancel = onCancel
    }

    /// A skill can be in both the saved list and the global skills folder (for example one imported
    /// from `~/.claude/skills`), which listed it twice. Keep the first of each name.
    private static func uniqueSkills(_ skills: [Skill]) -> [Skill] {
        var seen = Set<String>()
        return skills.filter { seen.insert($0.name.lowercased()).inserted }
    }

    /// Individual tools of each running MCP server. The server row above admits all of a server's
    /// tools; these admit one at a time, which is what a memory server such as Hindsight needs —
    /// an agent wants `recall` and `retain`, not `delete_bank`. Entries use the namespaced name
    /// the model calls (`mcp__<server>__<tool>`), which `SubAgentExecutor.toolSet` matches exactly.
    @ViewBuilder
    private var mcpToolPicker: some View {
        let advertised = MCPAdvertisedSnapshot.current
        let servers = appState.settings.mcpServers.filter { server in
            server.isEnabled && (advertised[server.id] ?? []).contains { MCPToolGate.isToolEnabled(server: server, toolName: $0) }
        }
        if !servers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                collapsibleHeading("MCP Tools", key: "mcp", font: .system(size: 12, weight: .bold))
                if isExpanded("mcp") {
                Text("Pick single tools from a server. Ticking the whole server above allows all of its tools.")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                ForEach(servers) { server in
                    let names = (advertised[server.id] ?? [])
                        .filter { MCPToolGate.isToolEnabled(server: server, toolName: $0) }
                        .sorted()
                    collapsibleHeading(server.name, key: "mcp:\(server.id)", font: .system(size: 11, weight: .semibold))
                    if isExpanded("mcp:\(server.id)") {
                    ForEach(names, id: \.self) { name in
                        let id = "mcp__\(server.id)__\(name)"
                        let wholeServer = "mcp_\(server.id)"
                        Toggle(isOn: Binding(
                            get: { draft.allowedToolIds.contains(id) || draft.allowedToolIds.contains(wholeServer) },
                            set: { on in
                                if on {
                                    if !draft.allowedToolIds.contains(id) { draft.allowedToolIds.append(id) }
                                } else {
                                    // Narrowing a whole-server grant: keep the others, drop this one.
                                    if draft.allowedToolIds.contains(wholeServer) {
                                        draft.allowedToolIds.removeAll { $0 == wholeServer }
                                        for other in names where other != name {
                                            let otherId = "mcp__\(server.id)__\(other)"
                                            if !draft.allowedToolIds.contains(otherId) { draft.allowedToolIds.append(otherId) }
                                        }
                                    }
                                    draft.allowedToolIds.removeAll { $0 == id }
                                }
                            }
                        )) {
                            Text(name)
                                .font(.system(size: 11, design: .monospaced))
                        }
                    }
                    }
                }
                }
            }
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: draft.avatar)
                        .font(.system(size: 16))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color(hex: draft.color))
                        .clipShape(Circle())

                    Text(draft.name.isEmpty ? "Create Agent" : "Edit \(draft.name)")
                        .font(.system(size: 14, weight: .bold))
                }
                Spacer()
                Button("Cancel", action: onCancel)
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Identity
                    VStack(alignment: .leading, spacing: 8) {
                        collapsibleHeading("Identity & Appearance", key: "identity", font: .system(size: 12, weight: .bold))

                        if isExpanded("identity") {
                        HStack {
                            Text("Avatar Icon:")
                                .font(.system(size: 11.5))
                            ForEach(availableAvatars, id: \.self) { av in
                                Button {
                                    draft.avatar = av
                                } label: {
                                    Image(systemName: av)
                                        .font(.system(size: 12))
                                        .padding(5)
                                        .background(draft.avatar == av ? ThemeColors.accent(for: appState.settings.accentColor).opacity(0.3) : Color.clear)
                                        .cornerRadius(6)
                                }
                                .buttonStyle(.hitTestable)
                            }
                        }

                        HStack {
                            Text("Color Theme:")
                                .font(.system(size: 11.5))
                            ForEach(availableColors, id: \.self) { col in
                                Button {
                                    draft.color = col
                                } label: {
                                    Circle()
                                        .fill(Color(hex: col))
                                        .frame(width: 16, height: 16)
                                        .overlay(
                                            Circle().stroke(Color.white, lineWidth: draft.color == col ? 2 : 0)
                                        )
                                }
                                .buttonStyle(.hitTestable)
                            }
                        }

                        TextField("Agent Name", text: $draft.name)
                            .textFieldStyle(.roundedBorder)
                        TextField("Role / Title", text: $draft.role)
                            .textFieldStyle(.roundedBorder)
                        TextField("Description", text: $draft.description)
                            .textFieldStyle(.roundedBorder)
                        }
                    }

                    Divider()

                    // Instructions & Persona
                    VStack(alignment: .leading, spacing: 8) {
                        collapsibleHeading("System Instructions & Persona", key: "persona", font: .system(size: 12, weight: .bold))
                        if isExpanded("persona") {
                            TextEditor(text: $draft.systemPrompt)
                                .font(.system(size: 11.5, design: .monospaced))
                                .frame(height: 110)
                                .padding(4)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 1))
                        }
                    }

                    Divider()

                    // Sub-Agents & Hierarchy
                    VStack(alignment: .leading, spacing: 8) {
                        collapsibleHeading("Sub-Agent Permissions & Hierarchy", key: "hierarchy", font: .system(size: 12, weight: .bold))

                        if isExpanded("hierarchy") {
                            Toggle("Can Spawn Child Sub-Agents", isOn: $draft.canSpawnSubAgents)
                            Toggle("Can Communicate with Other Agents", isOn: $draft.canCommunicateWithOthers)
                            Toggle("Auto-Delegate Complex Tasks", isOn: $draft.autoDelegate)
                            Stepper("Max Sub-Agent Nesting Depth: \(draft.maxSubAgentDepth)", value: $draft.maxSubAgentDepth, in: 1...5)
                        }
                    }

                    Divider()

                    // Computer control: a switch of its own, outside the tool list, so no preset turns it on.
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Computer control", isOn: Binding(
                            get: { draft.computerControl == true },
                            set: { draft.computerControl = $0 ? true : nil }
                        ))
                        .font(.system(size: 12, weight: .bold))
                        Text("Lets this agent see your main display and use the mouse and keyboard. Screenshots go to its model. Every click, keystroke and scroll asks you first. Needs a model that can see images, plus Screen Recording and Accessibility permission.")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // Allowed Tools
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            collapsibleHeading("Allowed Tools & Capabilities", key: "tools", font: .system(size: 12, weight: .bold))
                            Spacer()
                            Button("Select All") {
                                for t in appState.tools {
                                    if !draft.allowedToolIds.contains(t.id) {
                                        draft.allowedToolIds.append(t.id)
                                    }
                                }
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                        }

                        if isExpanded("tools") {
                        ForEach(appState.tools) { tool in
                            let isIncluded = draft.allowedToolIds.contains(tool.id) || draft.allowedToolIds.contains(tool.name)
                            Toggle(isOn: Binding(
                                get: { isIncluded },
                                set: { val in
                                    if val {
                                        if !draft.allowedToolIds.contains(tool.id) {
                                            draft.allowedToolIds.append(tool.id)
                                        }
                                    } else {
                                        draft.allowedToolIds.removeAll(where: { $0 == tool.id || $0 == tool.name })
                                    }
                                }
                            )) {
                                HStack(spacing: 6) {
                                    Image(systemName: tool.category.icon)
                                        .font(.system(size: 11))
                                        .foregroundColor(tool.category == .mcp ? ThemeColors.accent(for: appState.settings.accentColor) : .primary)
                                    Text(tool.displayName)
                                        .font(.system(size: 11.5, weight: .medium))
                                    Text("(\(tool.name))")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        }
                    }

                    mcpToolPicker

                    Divider()

                    // Allowed Skills
                    VStack(alignment: .leading, spacing: 8) {
                        collapsibleHeading("Skills", key: "skills", font: .system(size: 12, weight: .bold))
                        if isExpanded("skills") {
                        Text((draft.allowedSkillIds ?? []).isEmpty
                             ? "No restriction: this agent is shown every enabled skill."
                             : "Only the skills ticked below are shown to this agent.")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                        ForEach(Self.uniqueSkills(appState.skills + ProjectSkills.loadGlobal())) { skill in
                            Toggle(skill.name, isOn: Binding(
                                get: { skill.isAllowed(by: draft.allowedSkillIds) && !(draft.allowedSkillIds ?? []).isEmpty },
                                set: { on in
                                    var ids = draft.allowedSkillIds ?? []
                                    // An entry can be the id, the name, or a folder prefix such as "global:bama" for
                                    // "global:bama/SKILL.md" (how `isAllowed` reads them). Removing only an exact
                                    // match left the prefix entry behind, so the box stayed ticked.
                                    ids.removeAll { $0 == skill.id || $0 == skill.name || skill.id.hasPrefix($0 + "/") }
                                    if on { ids.append(skill.id) }
                                    draft.allowedSkillIds = ids
                                }
                            ))
                            .font(.system(size: 11.5))
                        }
                        }
                    }

                    Divider()

                    // LLM Parameters
                    VStack(alignment: .leading, spacing: 8) {
                        collapsibleHeading("LLM Model & Parameters", key: "llm", font: .system(size: 12, weight: .bold))

                        if isExpanded("llm") {
                        HStack {
                            Text("Model Provider:")
                                .font(.system(size: 11.5))
                            Picker("", selection: Binding(
                                get: { draft.providerId },
                                set: { newValue in
                                    // A model id belongs to one provider; keeping it across a switch
                                    // would name a model the new provider does not have.
                                    if newValue != draft.providerId { draft.modelId = "" }
                                    draft.providerId = newValue
                                }
                            )) {
                                Text("Inherit from chat").tag("")
                                ForEach(appState.providers.filter { $0.isEnabled }) { prov in
                                    Text(prov.name).tag(prov.id)
                                }
                            }
                        }

                        // Without a model the agent inherits its parent's, whatever the provider says.
                        if let provider = appState.providers.first(where: { $0.id == draft.providerId }) {
                            HStack {
                                Text("Model:")
                                    .font(.system(size: 11.5))
                                Picker("", selection: $draft.modelId) {
                                    Text("Inherit from chat").tag("")
                                    if !draft.modelId.isEmpty, !provider.models.contains(where: { $0.id == draft.modelId }) {
                                        Text(draft.modelId).tag(draft.modelId)
                                    }
                                    ForEach(provider.models) { model in
                                        Text(model.name).tag(model.id)
                                    }
                                }
                            }
                        }

                        HStack {
                            Text("Temperature (\(String(format: "%.2f", draft.temperature)))")
                                .font(.system(size: 11.5))
                            Slider(value: $draft.temperature, in: 0.0...1.0, step: 0.05)
                        }

                        Stepper("Max Output Tokens: \(draft.maxTokens)", value: $draft.maxTokens, in: 512...32768, step: 512)

                        // The turn uses `agent.reasoningEffort`, and this was the only one of the
                        // three sampling fields with no control on an existing agent: Settings
                        // seeds it into new agents only, so an agent created before you changed
                        // your mind could never be adjusted.
                        HStack {
                            Text("Reasoning Effort")
                                .font(.system(size: 11.5))
                            Picker("", selection: $draft.reasoningEffort) {
                                ForEach(ReasoningEffort.allCases, id: \.self) { effort in
                                    Text(effort.displayName).tag(effort)
                                }
                            }
                        }
                        }
                    }
                }
                .padding(16)
            }

            Divider()

            HStack {
                Spacer()
                Button("Save Agent") {
                    onSave(draft)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 540, height: 620)
        .background(ThemeColors.bg(for: appState.settings.theme))
    }
}

extension AgentsView {
    fileprivate func exportToolTemplate() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "agent-tools-template.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let template = AgentToolTemplate.capture(from: appState.agents, servers: appState.settings.mcpServers, name: "Exported role tools")
        try? template.jsonData().write(to: url)
    }

    fileprivate func importToolTemplate() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              let template = try? AgentToolTemplate.load(from: data) else { return }
        appState.applyToolTemplate(template)
    }
}
