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
    // MARK: - Workspaces
    public func saveWorkspace(_ workspace: Workspace) {
        if let idx = workspaces.firstIndex(where: { $0.id == workspace.id }) {
            workspaces[idx] = workspace
        } else {
            workspaces.append(workspace)
        }
        persistence.saveWorkspaces(workspaces)
        ensureWorkspaceFolderExists(for: workspace)
    }

    /// Create a workspace from the new-workspace sheet, and set up its folder when it is new or
    /// empty: starter files from `template` and a git repository, which session diffs, agent
    /// worktrees and `git_commit` all need. A folder that already has files is only registered.
    ///
    /// Code projects do not get the staged pipeline's `input/` and `output/` folders; they are
    /// for file-drop automations and were cluttering every repository.
    @discardableResult
    public func createWorkspace(
        name: String,
        category: WorkspaceCategory,
        assignedAgentId: String?,
        folderPath: String,
        template: WorkspaceBootstrap.StarterTemplate
    ) -> Workspace {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder: String
        if !folderPath.isEmpty {
            folder = (folderPath as NSString).expandingTildeInPath
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let baseWs = (home as NSString).appendingPathComponent(AppIdentity.workspacesRelativePath)
            folder = (baseWs as NSString).appendingPathComponent(trimmedName.replacingOccurrences(of: " ", with: "-"))
        }
        let ws = Workspace(
            name: trimmedName,
            icon: category.icon,
            color: ["#8B5CF6", "#3B82F6", "#10B981", "#EC4899", "#F59E0B", "#06B6D4"].randomElement() ?? "#8B5CF6",
            folderPath: folder,
            category: category,
            assignedAgentId: category == .agent ? assignedAgentId.flatMap { $0.isEmpty ? nil : $0 } : nil,
            isPipelineStagingEnabled: category != .project && template == .empty,
            inputFolderPath: "input",
            outputFolderPath: "output"
        )
        saveWorkspace(ws)

        let staging: Set<String> = ws.isPipelineStagingEnabled ? [ws.inputFolderPath, ws.outputFolderPath] : []
        Task { [weak self] in
            let outcome = await WorkspaceBootstrap.bootstrap(
                folder: folder,
                template: template,
                projectName: trimmedName,
                ignoring: staging
            )
            // An existing project picked with no template is the common case; nothing to say.
            let quiet = template == .empty && outcome.writtenFiles.isEmpty && !outcome.initialisedRepository
            guard !quiet, !outcome.summary.isEmpty else { return }
            self?.showToast(outcome.summary)
        }
        return ws
    }

    /// Register a folder that already exists on disk as a workspace, or switch to the workspace
    /// already pointing at it.
    ///
    /// `createWorkspace` is the path for "make me a new project"; this is the path for "I already
    /// have one". The distinction that matters is the duplicate check: without it, opening the
    /// same checkout twice leaves two entries in the switcher with separate session histories,
    /// and the user has no way to tell which one they are in.
    @discardableResult
    public func openExistingProject(at url: URL) -> Workspace {
        let path = (url.path as NSString).standardizingPath
        if let existing = workspaces.first(where: {
            ($0.folderPath as NSString).standardizingPath == path
        }) {
            switchWorkspace(to: existing.id)
            showToast("Opened '\(existing.name)'")
            return existing
        }
        let ws = createWorkspace(
            name: url.lastPathComponent,
            category: .project,
            assignedAgentId: nil,
            folderPath: path,
            template: .empty
        )
        switchWorkspace(to: ws.id)
        showToast("Opened '\(ws.name)'")
        return ws
    }

    public func deleteWorkspace(_ workspace: Workspace) {
        workspaces.removeAll(where: { $0.id == workspace.id })
        if activeWorkspaceId == workspace.id {
            if let first = workspaces.first {
                switchWorkspace(to: first.id)
            } else {
                let defaultWs = Workspace.default
                workspaces.append(defaultWs)
                switchWorkspace(to: defaultWs.id)
            }
        }
        persistence.saveWorkspaces(workspaces)
        showToast("Deleted workspace '\(workspace.name)'")
    }

    public func duplicateWorkspace(_ workspace: Workspace) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let baseWs = (home as NSString).appendingPathComponent(AppIdentity.workspacesRelativePath)
        let cleanName = "\(workspace.name) (Copy)"
        let newFolderPath = (baseWs as NSString).appendingPathComponent(cleanName.replacingOccurrences(of: " ", with: "-"))
        
        let newWs = Workspace(
            name: cleanName,
            icon: workspace.icon,
            color: workspace.color,
            folderPath: newFolderPath,
            category: workspace.category,
            assignedAgentId: workspace.assignedAgentId,
            isPipelineStagingEnabled: workspace.isPipelineStagingEnabled,
            inputFolderPath: workspace.inputFolderPath,
            outputFolderPath: workspace.outputFolderPath
        )
        saveWorkspace(newWs)
        showToast("Duplicated '\(workspace.name)'")
    }

    public func generateWorkspacesForAgents() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let baseWs = (home as NSString).appendingPathComponent(AppIdentity.workspacesRelativePath)
        var createdCount = 0

        for agent in agents {
            if !workspaces.contains(where: { $0.assignedAgentId == agent.id }) {
                let sanitizedName = agent.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "-")
                let wsFolder = (baseWs as NSString).appendingPathComponent(sanitizedName)
                let newWs = Workspace(
                    name: "\(agent.name) Workspace",
                    icon: agent.avatar.isEmpty ? "person.crop.circle" : agent.avatar,
                    color: agent.color.isEmpty ? "#8B5CF6" : agent.color,
                    folderPath: wsFolder,
                    category: .agent,
                    assignedAgentId: agent.id,
                    isPipelineStagingEnabled: true,
                    inputFolderPath: "input",
                    outputFolderPath: "output"
                )
                saveWorkspace(newWs)
                createdCount += 1
            }
        }

        if createdCount > 0 {
            showToast("Created \(createdCount) dedicated agent workspaces!")
        } else {
            showToast("All agents already have dedicated workspaces.")
        }
    }

    // MARK: - Watch Folders & Watch Items
    public func saveWatchItem(_ item: WatchItem) {
        if let idx = watchItems.firstIndex(where: { $0.id == item.id }) {
            watchItems[idx] = item
        } else {
            watchItems.append(item)
        }
        persistence.saveWatchItems(watchItems)
        restartWatchEngine()
        showToast("Watch target '\(item.name)' saved")
    }

    public func deleteWatchItem(_ item: WatchItem) {
        watchItems.removeAll(where: { $0.id == item.id })
        persistence.saveWatchItems(watchItems)
        restartWatchEngine()
        showToast("Deleted watch target '\(item.name)'")
    }

    public func restartWatchEngine() {
        let activeItems = watchItems.filter { $0.isEnabled }
        WatchFolderEngine.shared.startWatching(items: activeItems) { [weak self] item, eventSummary in
            guard let self = self else { return }
            Task { @MainActor in
                self.handleWatchEventTriggered(for: item, summary: eventSummary)
            }
        }
    }

    public func handleWatchEventTriggered(for item: WatchItem, summary: String) {
        if let idx = watchItems.firstIndex(where: { $0.id == item.id }) {
            var updated = watchItems[idx]
            updated.lastEventAt = Date()
            updated.lastEventSummary = summary
            updated.eventsCount += 1
            watchItems[idx] = updated
            persistence.saveWatchItems(watchItems)
        }

        showToast("⚡️ Watch event in '\(item.name)'")

        if item.autoGenerateArtifact {
            triggerWatchScan(item)
        }
    }

    public func triggerWatchScan(_ item: WatchItem) {
        let agent = agents.first(where: { $0.id == item.targetAgentId }) ?? currentAgent
        let provider = currentProvider
        let model = currentModel
        let ws = workspaces.first(where: { $0.id == item.workspaceId }) ?? currentWorkspace

        showToast("Generating \(item.artifactTemplate.displayName)...")

        Task { [weak self] in
            guard let self = self else { return }
            await WatchFolderEngine.shared.triggerManualScan(
                item: item,
                workspace: ws,
                agent: agent,
                provider: provider,
                model: model
            ) { [weak self] newArtifact in
                Task { @MainActor in
                    guard let self else { return }
                    self.saveArtifact(newArtifact)
                    if let idx = self.watchItems.firstIndex(where: { $0.id == item.id }) {
                        self.watchItems[idx].createdArtifactsCount += 1
                        self.persistence.saveWatchItems(self.watchItems)
                    }
                    self.showToast("🎉 Generated \(newArtifact.title)")
                }
            }
        }
    }
}
