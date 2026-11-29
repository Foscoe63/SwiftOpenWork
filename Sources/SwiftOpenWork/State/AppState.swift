import Foundation
import AppKit
import SwiftUI
import Combine
import SwiftOpenWorkCore
import SwiftOpenWorkStorage
import SwiftOpenWorkLocalInference
import SwiftOpenWorkEngine

public enum NavigationDestination: String, CaseIterable, Identifiable {
    case chat = "chat"
    case localModels = "localModels"
    case agents = "agents"
    case team = "team"
    case providers = "providers"
    case automations = "automations"
    case loops = "loops"
    case watchFolders = "watchFolders"
    case artifacts = "artifacts"
    case memory = "memory"
    case tools = "tools"
    case dashboard = "dashboard"
    case settings = "settings"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .chat: return "Chat & Sessions"
        case .localModels: return "Local Models"
        case .agents: return "AI Agents"
        case .team: return "Team Map"
        case .providers: return "Model Providers"
        case .automations: return "Automations"
        case .loops: return "Loops"
        case .watchFolders: return "Watch Folders"
        case .artifacts: return "Artifacts & Files"
        case .memory: return "Memory & Knowledge"
        case .tools: return "Tools & MCP"
        case .dashboard: return "Dashboard & Metrics"
        case .settings: return "Settings"
        }
    }

    public var icon: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right.fill"
        case .localModels: return "cube.fill"
        case .agents: return "person.3.sequence.fill"
        case .team: return "rectangle.3.group.fill"
        case .providers: return "server.rack"
        case .automations: return "bolt.badge.clock.fill"
        case .loops: return "repeat"
        case .watchFolders: return "eye.circle.fill"
        case .artifacts: return "folder.fill"
        case .memory: return "brain.head.profile"
        case .tools: return "hammer.fill"
        case .dashboard: return "chart.xyaxis.line"
        case .settings: return "gearshape.fill"
        }
    }
}

public enum InspectorTab: String, CaseIterable, Identifiable, Codable, Hashable {
    /// First, because reading and fixing what the agent wrote is the loop the rest supports.
    case editor = "editor"
    case preview = "preview"
    case subagents = "subagents"
    case comms = "comms"
    case artifacts = "artifacts"
    case files = "files"
    case tools = "tools"
    case terminal = "terminal"
    /// Panes mods open. Shown only while one is open.
    case mods = "mods"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .editor: return "Editor"
        case .preview: return "Preview"
        case .subagents: return "Sub-Agent Tree"
        // "Agent Messages" was the only title wide enough to need shrinking in the tab bar,
        // which made it the smallest text in a row of equal-width tabs.
        case .comms: return "Messages"
        case .artifacts: return "Artifacts"
        case .files: return "Files"
        case .tools: return "Tools"
        case .terminal: return "Terminal"
        case .mods: return "Mods"
        }
    }

    public var icon: String {
        switch self {
        case .editor: return "chevron.left.forwardslash.chevron.right"
        case .preview: return "safari"
        case .subagents: return "point.3.connected.trianglepath.dotted"
        case .comms: return "bubble.left.and.exclamationmark.bubble.right.fill"
        case .artifacts: return "doc.text.fill"
        case .files: return "folder.fill"
        case .tools: return "wrench.and.screwdriver.fill"
        case .terminal: return "terminal.fill"
        case .mods: return "puzzlepiece.extension.fill"
        }
    }
}

/// An agent run in progress that the chat window did not start.
public struct BackgroundRun: Equatable, Sendable, Identifiable {
    public var sessionId: String
    public var title: String
    public var id: String { sessionId }

    public init(sessionId: String, title: String) {
        self.sessionId = sessionId
        self.title = title
    }

    /// The header's status line. Pure, for tests.
    public static func statusLine(chatIsGenerating: Bool, runs: [BackgroundRun]) -> String {
        let chat = chatIsGenerating ? "Agent executing..." : "Agent ready"
        guard let first = runs.first else { return chat }
        let others = runs.count > 1 ? " +\(runs.count - 1) more" : ""
        return "\(chat) · “\(first.title)”\(others) running in background"
    }
}

public struct QueuedComposerMessage: Equatable, Sendable {
    public var text: String
    public var attachments: [MessageAttachment]

    public init(text: String, attachments: [MessageAttachment] = []) {
        self.text = text
        self.attachments = attachments
    }
}

@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()

    // MARK: - Navigation & Layout
    @Published public var navigationDestination: NavigationDestination = WindowLayoutStore.navigationDestination {
        didSet { WindowLayoutStore.navigationDestination = navigationDestination }
    }
    @Published public var isInspectorOpen: Bool = WindowLayoutStore.isInspectorOpen {
        didSet { WindowLayoutStore.isInspectorOpen = isInspectorOpen }
    }
    /// Inspector panes currently open in their own windows. The inspector shows a placeholder for
    /// these: the editor, the preview's web view and the terminal each have one live instance, and
    /// two windows cannot both host it.
    @Published public var detachedPanes: Set<InspectorTab> = []
    @Published public var inspectorTab: InspectorTab = WindowLayoutStore.inspectorTab {
        didSet { WindowLayoutStore.inspectorTab = inspectorTab }
    }
    @Published public var settingsTab: String = WindowLayoutStore.settingsTab {
        didSet { WindowLayoutStore.settingsTab = settingsTab }
    }
    @Published public var searchSessionText: String = ""
    @Published public var isSearchDialogOpen: Bool = false
    /// The "Pick 2 or more agents" sheet, opened from the sidebar.
    @Published public var isGroupPickerPresented: Bool = false
    @Published public var toastMessage: String? = nil

    // MARK: - Core Entities
    @Published public var workspaces: [Workspace] = []
    @Published public var activeWorkspaceId: String = "default-workspace" {
        didSet {
            WindowLayoutStore.workspaceId = activeWorkspaceId
            if oldValue != activeWorkspaceId { pullRequest = nil; refreshPullRequest() }
        }
    }
    /// The pull request for the active workspace's branch, as `gh` last reported it. nil until
    /// the first lookup, and while `gh` has nothing to say (see `PullRequestTools.Lookup`).
    @Published public var pullRequest: PullRequestTools.Lookup?
    /// Notes left while reviewing a diff, waiting to be sent to the agent as one message.
    @Published public var reviewComments: [ReviewComment] = []
    /// What the local model API is doing, for Settings. nil while it is off.
    @Published public var localAPIStatus: String?
    /// Whether the active workspace carries instructions or skills the person has yet to look at.
    @Published public var projectTrust: ProjectTrust.State = .nothingToLoad
    var pullRequestRefresh: Task<Void, Never>?
    var pullRequestTimer: Timer?
    @Published public var sessions: [Session] = []
    @Published public var currentSessionId: String? = nil {
        didSet {
            WindowLayoutStore.sessionId = currentSessionId
            ModHost.shared.setSession(id: currentSessionId ?? "", cwd: currentWorkspace.folderPath)
        }
    }
    @Published public var agents: [Agent] = []
    /// Departments, who sits in each, and what each shares. See `AppState+Team.swift`.
    @Published public var teamMap = TeamMapState()
    @Published public var providers: [ModelProvider] = []
    @Published public var tools: [Tool] = []
    @Published public var skills: [Skill] = []
    @Published public var customSlashCommands: [CustomSlashCommand] = []
    @Published public var plugins: [AppExtensionPlugin] = []
    @Published public var memories: [MemoryItem] = []
    @Published public var automations: [Automation] = []
    @Published public var loops: [AgentLoop] = []
    @Published public var watchItems: [WatchItem] = []
    @Published public var artifacts: [AutomationArtifact] = []
    @Published public var settings: AppSettings = AppSettings.default {
        didSet {
            persistence.saveSettings(settings)
            if oldValue.localAPIEnabled != settings.localAPIEnabled || oldValue.localAPIPort != settings.localAPIPort {
                applyLocalAPISettings()
            }
            // Switching the Agent Messages log off while its tab is selected would leave the
            // inspector on a tab that is no longer in the tab bar. Corrected here rather than in
            // the view, so nothing publishes a change during a view update.
            if !settings.showInterAgentCommunicationLogs, inspectorTab == .comms {
                inspectorTab = .tools
            }
        }
    }
    @Published public var interAgentMessages: [AgentMessage] = []
    @Published public var activeSubAgentTasks: [SubAgentTask] = []
    @Published public var localMLXModels: [LocalMLXModel] = []
    @Published public var isScanningMLX: Bool = false
    /// Model ids currently held in-process by NativeMLXService (Metal/RAM).
    @Published public var loadedMLXModelIds: [String] = []

    // MARK: - Runtime
    @Published public var isGenerating: Bool = false {
        // The turn may have rewritten files open in the editor. The poll would notice within a
        // second and a half; checking now means the tab is current the moment the reply lands.
        didSet { if oldValue && !isGenerating { EditorWorkspace.shared.checkAllAgainstDisk() } }
    }
    /// A width the inspector should grow to, set when something opens that needs room (the editor
    /// or the preview in a narrow inspector). MainView consumes and clears it.
    @Published public var inspectorWidthRequest: Double?
    /// Agent runs with no window driving them — automations, Shortcuts, Siri — in start order.
    /// `isGenerating` describes only the chat turn on screen.
    @Published public var backgroundRuns: [BackgroundRun] = []
    @Published public var composerText: String = ""
    /// Attachments offered to the composer from elsewhere — a preview screenshot or a picked
    /// element. The composer owns its attachment list, so it takes these and clears the inbox.
    @Published public var composerAttachmentInbox: [MessageAttachment] = []
    /// When a streaming reply last reached `sessions.json`; see `onMessageUpdated`.
    var lastStreamingSessionSave = Date.distantPast
    /// Follow-up typed while a turn is running — sent automatically when the turn finishes.
    @Published public var queuedFollowUp: QueuedComposerMessage?
    /// Identifies the turn that owns `isGenerating`; see `sendMessage`.
    var activeTurnToken: UUID?
    /// Consecutive automatic Continues sent for a session, by session id. Reset whenever the user
    /// sends anything themselves; capped in `maybeAutoContinue` so a stuck turn surfaces the
    /// ordinary Continue button instead of looping unattended forever.
    var autoContinueChainCounts: [String: Int] = [:]
    static let autoContinueChainCap = 4
    /// An external agent's turn is many model calls re-sending a large context, and it may be on
    /// Opus; a chain of them is where an allowance goes, so it gets fewer automatic retries.
    static let externalAutoContinueChainCap = 2
    /// Pending delayed resumes (backoff or a usage-limit reset), by session id.
    var resumeTasks: [String: Task<Void, Never>] = [:]
    /// Set by tool cards when the user wants the turn-change sheet; ChatView observes it.
    @Published public var presentTurnChangeReview: Bool = false
    /// Messages in the current session whose turn can be rewound. Held as a set so the transcript
    /// can decorate every row without an actor hop per message.
    @Published public var restorableMessageIds: Set<String> = []
    /// A restore the user has asked for but not yet confirmed. Nothing is written until they do.
    @Published public var pendingRestore: PendingRestore?
    @Published public var selectedAgentId: String = "lead-assistant"
    @Published public var selectedProviderId: String = "builtin-mlx-local"
    @Published public var selectedModelId: String = "llama3:latest"
    /// When the current turn began, so a finished one can say how long it took.
    var turnStartedAt: Date?
    @Published public var isReasoningEnabled: Bool = true
    @Published public var pullModelProgress: Double = 0.0
    @Published public var pullModelStatusText: String = ""
    @Published public var isPullingModel: Bool = false
    var currentExecutionTask: Task<Void, Never>? = nil
    private var mlxLoadedObserver: MLXLoadedModelsObserver?
    /// An agent's team-note tool call changes the Team map file from its own thread; this picks it up.
    var teamMapObserver: NSObjectProtocol?

    let persistence = PersistenceManager.shared

    public init() {
        // Also done at app launch; repeated here for anything that creates the state without it.
        LocalInferenceWiring.install()
        // Before anything reads preferences or the Keychain: 1.1 stored them under another name.
        LegacyIdentityMigration.runIfNeeded()
        loadAll()
        ProjectTrust.grandfather(workspaceRoots: workspaces.map(\.folderPath))
        refreshPullRequest()
        applyLocalAPISettings()
        EngineHosting.host = self
        MCPInput.setEnabled(true) // the chat can now show connector questions and model requests
        configureMods()
        recoverInterruptedAutomationRuns()
        recoverInterruptedLoops()
        mlxLoadedObserver = MLXLoadedModelsObserver { [weak self] in
            self?.refreshLoadedMLXModels()
        }
        refreshLoadedMLXModels()
        teamMapObserver = NotificationCenter.default.addObserver(forName: .teamMapChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadTeamMap() }
        }
    }

    deinit {
        currentExecutionTask?.cancel()
    }

    public func refreshLoadedMLXModels() {
        loadedMLXModelIds = NativeMLXService.shared.loadedModelIds
    }

    public func loadAll() {
        self.workspaces = persistence.loadWorkspaces()
        self.settings = persistence.loadSettings()
        // There used to be a block here that wrote "/Volumes/Storage/Models" into the user's
        // settings whenever that path existed and the field was empty — a hardcoded developer
        // volume, persisted into their configuration without asking. `knownMLXSearchRoots`
        // sweeps the mounted volumes for library folders already, so an empty field is not a
        // gap to be filled.
        self.providers = persistence.loadProviders()
        var loadedAgents = persistence.loadAgents()
        // Claude Code (CLI), Claude Code (Desktop) and OpenCode exist on every Mac; each Mac signs
        // in to them from Settings → Agent Sign-ins.
        if AgentSignInProfile.seedMissing(into: &loadedAgents) { persistence.saveAgents(loadedAgents) }
        self.agents = loadedAgents
        self.teamMap = persistence.loadTeamMap()
        self.sessions = persistence.loadSessions()
        self.tools = persistence.loadTools()
        self.skills = persistence.loadSkills()
        self.customSlashCommands = persistence.loadSlashCommands()
        self.plugins = persistence.loadPlugins()
        self.memories = persistence.loadMemories()
        self.automations = persistence.loadAutomations()
        self.loops = persistence.loadLoops()
        self.watchItems = persistence.loadWatchItems()
        self.artifacts = persistence.loadArtifacts()

        // Hydrate active workspace from settings / last-used layout
        if let savedWs = WindowLayoutStore.workspaceId,
           workspaces.contains(where: { $0.id == savedWs }) {
            self.activeWorkspaceId = savedWs
        } else if workspaces.contains(where: { $0.id == settings.defaultWorkspaceId }) {
            self.activeWorkspaceId = settings.defaultWorkspaceId
        } else if let firstWs = workspaces.first {
            self.activeWorkspaceId = firstWs.id
        }

        // Ensure default local providers (omlx, vmlx) exist in user configuration if upgraded
        let defaults = PersistenceManager.shared.defaultProviders
        for def in defaults {
            if !providers.contains(where: { $0.id == def.id || $0.kind == def.kind }) {
                providers.append(def)
            }
        }
        persistence.saveProviders(providers)

        // Ensure workspace folder exists
        ensureWorkspaceFolderExists(for: currentWorkspace)

        // Select last session when possible; otherwise first for active workspace
        let activeWsSessions = sessions.filter { $0.workspaceId == activeWorkspaceId && !$0.isArchived }
        let restoredSession: Session?
        if let savedSessionId = WindowLayoutStore.sessionId,
           let match = sessions.first(where: { $0.id == savedSessionId && !$0.isArchived }) {
            restoredSession = match
            if workspaces.contains(where: { $0.id == match.workspaceId }) {
                self.activeWorkspaceId = match.workspaceId
            }
        } else {
            restoredSession = activeWsSessions.first ?? sessions.first
        }

        if let first = restoredSession {
            self.currentSessionId = first.id
            self.selectedAgentId = first.agentId
            self.selectedProviderId = first.providerId.isEmpty ? settings.defaultProviderId : first.providerId
            self.selectedModelId = first.modelId.isEmpty ? settings.defaultModelId : first.modelId
            self.interAgentMessages = first.interAgentMessages
            self.activeSubAgentTasks = first.activeSubAgentTasks
            WindowLayoutStore.sessionId = first.id
            WindowLayoutStore.workspaceId = activeWorkspaceId
        } else {
            self.selectedProviderId = settings.defaultProviderId
            self.selectedModelId = settings.defaultModelId
        }

        // Validate selectedProviderId & selectedModelId are valid and present
        // Existence is not enough: a disabled provider passes that check and then fails every
        // turn against a server that is deliberately not running.
        self.selectedProviderId = ProviderSelection.correctedSelectionId(
            providers: providers,
            selectedId: selectedProviderId
        )
        let activeProv = currentProvider
        let isLocalMLX = localMLXModels.contains(where: { $0.id == selectedModelId }) || LocalMLXEngine.curatedModels.contains(where: { $0.id == selectedModelId })
        if !activeProv.models.contains(where: { $0.id == selectedModelId }) && !isLocalMLX {
            self.selectedModelId = activeProv.models.first?.id ?? "llama3:latest"
        }

        // Initialize active file monitors
        restartWatchEngine()
        
        // Sync MCP tools inventory
        syncMcpTools()

        // Scan local MLX models
        rescanMLXModels()

        if settings.autoLoadTopMLXModelOnLaunch {
            preloadDefaultMLXModel()
        }
    }

    /// Warm the in-process MLX model the next turn will most likely need.
    ///
    /// The first turn against a large local checkpoint pays minutes of loading while the user
    /// waits on an answer. Done at launch, that cost lands where nothing is blocked on it.
    ///
    /// Preloads the *configured* model rather than whichever is flagged a top pick: loading a
    /// model the user has not selected would spend tens of gigabytes of memory on a guess, and the
    /// turn would then load the real one anyway.
    func preloadDefaultMLXModel() {
        let modelId = settings.defaultModelId
        guard !modelId.isEmpty else { return }
        // Only for the in-process path. A server-backed provider loads on its own side, and a
        // cloud model has nothing to load.
        let provider = providers.first { $0.id == settings.defaultProviderId }
        guard provider?.kind == .omlx || provider?.kind == .vmlx else { return }
        guard LocalMLXEngine.shared.resolveLocalModelDirectory(modelId: modelId, settings: settings) != nil else {
            // Not on disk. Preloading would start a multi-gigabyte download nobody asked for.
            return
        }
        NativeMLXService.shared.preload(modelId: modelId)
    }

    public var currentWorkspace: Workspace {
        workspaces.first(where: { $0.id == activeWorkspaceId }) ?? Workspace.default
    }

    public var currentSession: Session? {
        guard let id = currentSessionId else { return sessions.first }
        return sessions.first(where: { $0.id == id })
    }

    public var currentAgent: Agent {
        agents.first(where: { $0.id == selectedAgentId }) ?? agents.first ?? Agent(id: "default", name: "Assistant")
    }

    /// The provider resolution for this session, including whether the turn must be refused.
    public var currentProviderResolution: ProviderSelection.Resolution? {
        // Matching on id alone would hand back a provider the user switched off — the exact
        // state a stale `defaultProviderId` produces — and the fallback below would never run.
        ProviderSelection.resolve(providers: providers, selectedId: selectedProviderId)
    }

    public var currentProvider: ModelProvider {
        currentProviderResolution?.provider
            ?? ModelProvider(name: "Default", type: .local, kind: .ollama)
    }

    public var currentModel: ModelInfo {
        let prov = currentProvider
        if let found = prov.models.first(where: { $0.id == selectedModelId }) {
            return found
        }
        if let local = localMLXModels.first(where: { $0.id == selectedModelId }) ?? LocalMLXEngine.curatedModels.first(where: { $0.id == selectedModelId }) {
            return ModelInfo(
                id: local.id,
                name: "\(local.name) (\(local.quantization ?? "MLX"))",
                providerId: prov.id,
                contextWindow: local.contextWindow ?? 131072,
                supportsVision: local.isVLM,
                supportsReasoning: local.useCase == .reasoning,
                supportsStreaming: true,
                supportsTools: true,
                description: local.description,
                isDefault: local.isTopPick,
                speedTier: local.useCase == .fast ? "Fast" : "Powerful"
            )
        }
        return prov.models.first ?? ModelInfo(id: selectedModelId, name: selectedModelId)
    }

    public func selectLocalMLXModel(_ model: LocalMLXModel) {
        // Free GPU/RAM from any previously loaded in-process model before switching.
        let previouslyLoaded = NativeMLXService.shared.loadedModelIds.filter { $0 != model.id }
        if !previouslyLoaded.isEmpty {
            _ = NativeMLXService.shared.unloadAll()
            // Keep the newly selected id unloaded until first chat turn loads it.
            refreshLoadedMLXModels()
        }

        // Ensure Apple Silicon built-in provider exists and is enabled
        if let omlxIdx = providers.firstIndex(where: { $0.kind == .omlx }) {
            providers[omlxIdx].isEnabled = true
            providers[omlxIdx].name = "Apple Silicon (Built-in)"
            selectedProviderId = providers[omlxIdx].id

            // Ensure model info exists in provider's model list
            if !providers[omlxIdx].models.contains(where: { $0.id == model.id }) {
                let info = ModelInfo(
                    id: model.id,
                    name: "\(model.name) (\(model.quantization ?? "MLX"))",
                    providerId: providers[omlxIdx].id,
                    contextWindow: model.contextWindow ?? 131072,
                    supportsVision: model.isVLM,
                    supportsReasoning: model.useCase == .reasoning,
                    supportsStreaming: true,
                    supportsTools: true,
                    description: model.description,
                    isDefault: model.isTopPick,
                    speedTier: model.useCase == .fast ? "Fast" : "Powerful"
                )
                providers[omlxIdx].models.append(info)
                persistence.saveProviders(providers)
            }
        } else {
            let newOmlx = ModelProvider(
                id: "builtin-mlx-local",
                name: "Apple Silicon (Built-in)",
                type: .local,
                kind: .omlx,
                baseUrl: "http://127.0.0.1:8000/v1",
                isEnabled: true,
                models: [
                    ModelInfo(
                        id: model.id,
                        name: "\(model.name) (\(model.quantization ?? "MLX"))",
                        providerId: "builtin-mlx-local",
                        contextWindow: model.contextWindow ?? 131072,
                        supportsVision: model.isVLM,
                        supportsReasoning: model.useCase == .reasoning,
                        supportsStreaming: true,
                        supportsTools: true,
                        description: model.description,
                        isDefault: true,
                        speedTier: "Fast"
                    )
                ]
            )
            providers.append(newOmlx)
            selectedProviderId = newOmlx.id
            persistence.saveProviders(providers)
        }

        selectedModelId = model.id

        // Update active session with the selected model
        if var curr = currentSession {
            curr.providerId = selectedProviderId
            curr.modelId = selectedModelId
            if let idx = sessions.firstIndex(where: { $0.id == curr.id }) {
                sessions[idx] = curr
                persistence.saveSessions(sessions)
            }
        }

        if previouslyLoaded.isEmpty {
            showToast("Active model: \(model.name)")
        } else {
            showToast("Switched to \(model.name) — previous model unloaded from memory")
        }
    }

    /// Unload one in-process MLX model from Metal/RAM.
    public func unloadMLXModel(id modelId: String) {
        let unloaded = NativeMLXService.shared.unload(modelId: modelId)
        refreshLoadedMLXModels()
        if unloaded {
            let name = localMLXModels.first(where: { $0.id == modelId })?.name ?? modelId
            showToast("Unloaded \(name) from memory")
        } else {
            showToast("Model was not loaded in memory")
        }
    }

    /// Unload every in-process MLX model.
    public func unloadAllMLXModels() {
        let count = NativeMLXService.shared.unloadAll()
        refreshLoadedMLXModels()
        if count > 0 {
            showToast("Unloaded \(count) model\(count == 1 ? "" : "s") from memory")
        } else {
            showToast("No models currently loaded in memory")
        }
    }

    /// Switch to a non-MLX provider model and persist the choice on the active session.
    public func selectProviderModel(providerId: String, modelId: String) {
        guard providers.contains(where: { $0.id == providerId }) else { return }
        // Leaving built-in MLX — free any in-process weights.
        if currentProvider.kind == .omlx || currentProvider.kind == .vmlx {
            _ = NativeMLXService.shared.unloadAll()
            refreshLoadedMLXModels()
        }
        selectedProviderId = providerId
        selectedModelId = modelId

        if var curr = currentSession {
            curr.providerId = providerId
            curr.modelId = modelId
            if let idx = sessions.firstIndex(where: { $0.id == curr.id }) {
                sessions[idx] = curr
                persistence.saveSessions(sessions)
            }
        }

        let name = providers.first(where: { $0.id == providerId })?.models.first(where: { $0.id == modelId })?.name
            ?? modelId
        showToast("Active model: \(name)")
    }

    // MARK: - Settings
    public func updateSettings(_ newSettings: AppSettings) {
        self.settings = newSettings
        persistence.saveSettings(newSettings)
        showToast("Settings saved")
    }
}

extension AppState: EngineHost {
    /// The preview sits beside chat and tools; anywhere else, opening it would move the user.
    public func revealPreviewIfWatched() {
        if navigationDestination != .chat && navigationDestination != .tools { return }
        revealInspector(tab: .preview, minimumWidth: 560)
    }
}

/// Calls `onChange` on the main actor whenever the MLX engine loads or unloads a model.
///
/// The engine posts from whatever thread it is on, so the handler hops to the main actor itself.
/// Selector-based, so NotificationCenter drops the registration when this object is freed and
/// `AppState.deinit` has no observer token to remove.
@MainActor
private final class MLXLoadedModelsObserver: NSObject {
    let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(loadedModelsDidChange), name: .mlxLoadedModelsDidChange, object: nil
        )
    }

    @objc nonisolated private func loadedModelsDidChange(_ note: Notification) {
        Task { @MainActor in self.onChange() }
    }
}
