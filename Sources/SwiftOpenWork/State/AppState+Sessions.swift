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
    // MARK: - Sessions Operations
    public func createNewSession(agentId: String? = nil) {
        // Settings' default agent is the fallback when the selection no longer names a real
        // agent — previously the setting existed and nothing ever read it.
        let fallbackAgent = agents.contains(where: { $0.id == selectedAgentId })
            ? selectedAgentId
            : (agents.contains(where: { $0.id == settings.defaultAgentId }) ? settings.defaultAgentId : selectedAgentId)
        let chosenAgent = agentId ?? fallbackAgent
        let newSession = Session(
            workspaceId: activeWorkspaceId,
            title: "New Session",
            agentId: chosenAgent,
            providerId: selectedProviderId,
            modelId: selectedModelId,
            messages: []
        )
        sessions.insert(newSession, at: 0)
        currentSessionId = newSession.id
        interAgentMessages.removeAll()
        activeSubAgentTasks.removeAll()
        persistence.saveSessions(sessions)
        navigationDestination = .chat

        // `.onSessionCreated` automations fire here. `HeadlessAgentTurn` builds its session
        // directly rather than calling this method, so an automation cannot trigger itself.
        AutomationScheduler.shared.sessionWasCreated()
    }

    /// A session with nothing said in it yet, in the active workspace, that a new chat can take
    /// over instead of leaving an empty one behind in the sidebar.
    var reusableEmptySession: Session? {
        guard let session = currentSession,
              session.messages.isEmpty,
              !session.isArchived,
              session.workspaceId == activeWorkspaceId else { return nil }
        return session
    }

    /// Chat with one specific agent, in the active workspace.
    ///
    /// The welcome screen's "Work with an agent" grid. An empty chat is repurposed rather than
    /// stacking another empty session under it.
    public func startChat(with agentId: String) {
        guard agents.contains(where: { $0.id == agentId }) else { return }
        selectedAgentId = agentId
        if var session = reusableEmptySession, let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            session.agentId = agentId
            session.participantIds = []
            session.updatedAt = Date()
            sessions[idx] = session
            persistence.saveSessions(sessions)
            navigationDestination = .chat
        } else {
            createNewSession(agentId: agentId)
        }
    }

    /// Start a group chat with `participantIds`, in the active workspace (so a project's folder,
    /// instructions and skills apply to the whole room).
    ///
    /// Needs two agents or more; ids that no longer name an agent are dropped, and if that leaves
    /// fewer than two nothing is created.
    @discardableResult
    public func createGroupSession(participantIds: [String]) -> Session? {
        var seen = Set<String>()
        let ids = participantIds.filter { id in
            agents.contains(where: { $0.id == id }) && seen.insert(id).inserted
        }
        guard ids.count >= 2 else {
            showToast("Pick at least two agents for a group chat")
            return nil
        }
        if var session = reusableEmptySession, let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            session.agentId = ids[0]
            session.participantIds = ids
            session.groupFollowUp = false
            session.title = "Group chat"
            session.updatedAt = Date()
            sessions[idx] = session
            persistence.saveSessions(sessions)
            selectSession(session)
            navigationDestination = .chat
            return session
        }
        createNewSession(agentId: ids[0])
        guard let id = currentSessionId, let idx = sessions.firstIndex(where: { $0.id == id }) else { return nil }
        sessions[idx].participantIds = ids
        sessions[idx].title = "Group chat"
        persistence.saveSessions(sessions)
        return sessions[idx]
    }

    /// The room option "others re-plan" on the current group chat.
    public func setGroupFollowUp(_ on: Bool) {
        guard let id = currentSessionId, let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].groupFollowUp = on
        persistence.saveSessions(sessions)
    }

    /// The agents in a group session, in the order they were picked. Agents deleted since are skipped.
    public func participants(of session: Session) -> [Agent] {
        session.participantIds.compactMap { id in agents.first(where: { $0.id == id }) }
    }

    /// Branch the current session at `messageId` into a new one, and switch to it.
    ///
    /// Only the conversation branches. See `SessionFork` for why the working tree deliberately does
    /// not, and how the fork says so rather than pretending otherwise.
    @discardableResult
    public func forkSession(_ session: Session, at messageId: String) -> Session? {
        guard let outcome = SessionFork.fork(session, at: messageId) else {
            showToast("Nothing after this message to fork away from")
            return nil
        }
        sessions.insert(outcome.session, at: 0)
        persistence.saveSessions(sessions)
        selectSession(outcome.session)
        navigationDestination = .chat

        if outcome.divergedFiles.isEmpty {
            showToast("Forked to '\(outcome.session.title)'")
        } else {
            // Naming the count here, not just in the transcript: a user who forks and immediately
            // types a new instruction should not first have to notice a note.
            showToast("Forked — \(outcome.divergedFiles.count) file(s) changed after this point are still on disk")
        }
        return outcome.session
    }

    /// The user's explicit pick of the active agent. Recorded on the current session too, because
    /// `selectSession` and launch restore `selectedAgentId` from the session — without this a pick
    /// was undone the next time the session was reopened.
    public func setActiveAgent(_ agentId: String) {
        guard agents.contains(where: { $0.id == agentId }) else { return }
        selectedAgentId = agentId
        if var session = currentSession, !session.isGroup, session.agentId != agentId,
           let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            session.agentId = agentId
            sessions[idx] = session
            persistence.saveSessions(sessions)
        }
    }

    public func selectSession(_ session: Session) {
        currentSessionId = session.id
        refreshRestorePoints()
        selectedAgentId = session.agentId
        if !session.providerId.isEmpty { selectedProviderId = session.providerId }
        if !session.modelId.isEmpty { selectedModelId = session.modelId }
        interAgentMessages = session.interAgentMessages
        activeSubAgentTasks = session.activeSubAgentTasks
        // Keep chat header + sidebar workspace pickers aligned with the session.
        if workspaces.contains(where: { $0.id == session.workspaceId }),
           activeWorkspaceId != session.workspaceId {
            activeWorkspaceId = session.workspaceId
            settings.defaultWorkspaceId = session.workspaceId
            persistence.saveSettings(settings)
        }
    }

    /// Assign the active chat session to a workspace and sync `activeWorkspaceId`
    /// (sidebar "Core Workspaces & Research" + chat header stay in lockstep).
    public func assignCurrentSessionWorkspace(to workspaceId: String) {
        guard let target = workspaces.first(where: { $0.id == workspaceId }) else { return }

        activeWorkspaceId = target.id
        settings.defaultWorkspaceId = target.id
        persistence.saveSettings(settings)
        ensureWorkspaceFolderExists(for: target)

        if let assignedAgentId = target.assignedAgentId, agents.contains(where: { $0.id == assignedAgentId }) {
            selectedAgentId = assignedAgentId
        }

        if var session = currentSession, let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            session.workspaceId = target.id
            if let assignedAgentId = target.assignedAgentId {
                session.agentId = assignedAgentId
            }
            sessions[idx] = session
            persistence.saveSessions(sessions)
            showToast("Session workspace: \(target.name)")
        } else {
            createNewSession(agentId: target.assignedAgentId ?? selectedAgentId)
            showToast("Switched to '\(target.name)'")
        }
    }

    public func deleteSession(_ session: Session) {
        AIMemoryHooks.shared.noteSessionEnd(sessionId: session.id, reason: "deleted")
        sessions.removeAll(where: { $0.id == session.id })
        if currentSessionId == session.id {
            currentSessionId = sessions.first?.id
        }
        persistence.saveSessions(sessions)
        // Snapshots of a transcript nobody can open are just disk use.
        let id = session.id
        Task {
            await SessionCheckpointStore.shared.deleteAll(forSession: id)
            await FileCheckpointStore.shared.discard(session: id)
        }
        refreshRestorePoints()
    }

    // MARK: - Restore points

    /// A restore the user has been shown but not yet agreed to.
    public struct PendingRestore: Identifiable, Sendable {
        public var id: String { checkpointId }
        public var checkpointId: String
        public var messageId: String
        public var label: String
        public var plan: SessionCheckpointStore.RestorePlan
    }

    /// Ask `gh` about the active workspace's branch, off the main thread. Cheap enough to call after
    /// every turn; a lookup already in flight is replaced rather than stacked.
    public func refreshPullRequest() {
        projectTrust = ProjectTrust.state(workspaceRoot: currentWorkspace.folderPath)
        let folder = currentWorkspace.folderPath
        guard !folder.isEmpty else { pullRequest = nil; return }
        pullRequestRefresh?.cancel()
        pullRequestRefresh = Task { [weak self] in
            let result = await PullRequestTools.lookup(in: folder)
            guard !Task.isCancelled, let self, self.currentWorkspace.folderPath == folder else { return }
            self.pullRequest = result
        }
        if pullRequestTimer == nil {
            // CI finishes on its own schedule. Checked while the app is in use, and only while a
            // check is still running; a finished PR is not polled.
            pullRequestTimer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, NSApp.isActive else { return }
                    if case .status(let status)? = self.pullRequest, !status.pending.isEmpty { self.refreshPullRequest() }
                }
            }
        }
    }

    /// Start, restart or stop the local model API to match the settings.
    public func applyLocalAPISettings() {
        let server = LocalAPIServer.shared
        guard settings.localAPIEnabled else {
            server.stop()
            localAPIStatus = nil
            return
        }
        let port = UInt16(clamping: max(1024, settings.localAPIPort))
        do {
            try server.start(port: port, token: LocalAPIServer.currentToken(), backend: LiveLocalAPIBackend())
            localAPIStatus = "Listening on http://127.0.0.1:\(port)"
        } catch {
            localAPIStatus = "Could not start: \(error.localizedDescription)"
        }
    }

    public func decideProjectTrust(_ trusted: Bool) {
        ProjectTrust.decide(workspaceRoot: currentWorkspace.folderPath, trusted: trusted)
        projectTrust = ProjectTrust.state(workspaceRoot: currentWorkspace.folderPath)
    }

    public func addReviewComment(_ comment: ReviewComment) {
        reviewComments.append(comment)
    }

    public func removeReviewComment(_ id: UUID) {
        reviewComments.removeAll { $0.id == id }
    }

    /// Send every collected review comment to the agent, as one message.
    public func sendReviewComments() {
        let prompt = ReviewComment.prompt(for: reviewComments)
        guard !prompt.isEmpty else { return }
        reviewComments = []
        sendMessage(text: prompt)
    }

    /// Hand a red CI run to the agent.
    public func fixFailingChecks() {
        guard case .status(let status)? = pullRequest, !status.failing.isEmpty else { return }
        let names = status.failing.map(\.name).joined(separator: ", ")
        sendMessage(text: "CI is failing on pull request #\(status.number) (\(names)). Call pr_status with include_failed_logs to read the failure, find the cause, fix it, and run the tests locally before you stop. Do not push or open anything.")
    }

    public func refreshRestorePoints() {
        guard let id = currentSessionId else {
            restorableMessageIds = []
            return
        }
        Task { [weak self] in
            let ids = await SessionCheckpointStore.shared.restorableMessageIds(forSession: id)
            guard let self, self.currentSessionId == id else { return }
            self.restorableMessageIds = ids
        }
    }

    /// Work out what rewinding to a message would do, and show it. Writes nothing.
    public func prepareRestore(toMessageId messageId: String) {
        guard let sessionId = currentSessionId else { return }
        Task { [weak self] in
            guard let checkpoint = await SessionCheckpointStore.shared.checkpoint(
                forSession: sessionId, messageId: messageId
            ) else {
                self?.showToast("No file snapshot was kept for that turn")
                return
            }
            let plan = await SessionCheckpointStore.shared.plan(
                sessionId: sessionId, checkpointId: checkpoint.id
            )
            guard let self else { return }
            guard !plan.isEmpty else {
                self.showToast("Nothing to restore — those turns changed no files")
                return
            }
            self.pendingRestore = PendingRestore(
                checkpointId: checkpoint.id,
                messageId: messageId,
                label: checkpoint.label,
                plan: plan
            )
        }
    }

    public func cancelPendingRestore() {
        pendingRestore = nil
    }

    public func confirmPendingRestore() {
        guard let pending = pendingRestore, let sessionId = currentSessionId else { return }
        pendingRestore = nil
        Task { [weak self] in
            let outcome = await SessionCheckpointStore.shared.restore(
                sessionId: sessionId, checkpointId: pending.checkpointId
            )
            guard let self else { return }
            self.refreshRestorePoints()
            self.showToast(Self.describeRestore(outcome))
        }
    }

    /// Say what actually happened, including what could not be put back. A restore that quietly
    /// skipped a file would leave the user believing in a state their disk is not in.
    static func describeRestore(_ outcome: SessionCheckpointStore.RestoreOutcome) -> String {
        var parts: [String] = []
        let changed = outcome.restored.count + outcome.deleted.count
        parts.append("Restored \(changed) file(s) across \(outcome.turnsUndone) turn(s)")
        if !outcome.deleted.isEmpty {
            parts.append("\(outcome.deleted.count) created file(s) removed")
        }
        if !outcome.unrecoverable.isEmpty {
            parts.append("\(outcome.unrecoverable.count) could not be snapshotted and were left alone")
        }
        if !outcome.failed.isEmpty {
            parts.append("\(outcome.failed.count) failed to write")
        }
        return parts.joined(separator: " · ")
    }

    public func togglePinSession(_ session: Session) {
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx].isPinned.toggle()
            persistence.saveSessions(sessions)
        }
    }

    public func archiveSession(_ session: Session) {
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx].isArchived.toggle()
            if sessions[idx].isArchived {
                AIMemoryHooks.shared.noteSessionEnd(sessionId: session.id, reason: "archived")
            }
            persistence.saveSessions(sessions)
        }
    }

    public func renameSession(_ session: Session, newTitle: String) {
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx].title = newTitle
            persistence.saveSessions(sessions)
        }
    }

    public enum SessionExportFormat {
        case markdown
        case json
        case html
    }

    public func exportCurrentSession(as format: SessionExportFormat) {
        guard let session = currentSession, !session.messages.isEmpty else {
            showToast("Session is empty")
            return
        }

        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        let safeTitle = session.title.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)

        switch format {
        case .markdown:
            savePanel.nameFieldStringValue = "\(safeTitle).md"
            savePanel.allowedContentTypes = [.plainText]
        case .json:
            savePanel.nameFieldStringValue = "\(safeTitle).json"
            savePanel.allowedContentTypes = [.json]
        case .html:
            savePanel.nameFieldStringValue = "\(safeTitle).html"
            savePanel.allowedContentTypes = [.html]
        }

        if savePanel.runModal() == .OK, let url = savePanel.url {
            do {
                switch format {
                case .markdown:
                    var md = "# \(session.title)\n\n"
                    md += "*Exported from SwiftOpenWork on \(Date().formatted())*\n\n---\n\n"
                    for m in session.messages {
                        let sender = m.role == .user ? "**User**" : "**\(m.agentName ?? "Agent")** (\(m.modelId ?? "LLM"))"
                        md += "### \(sender) - \(m.timestamp.formatted())\n\n"
                        if let r = m.reasoning, !r.isEmpty {
                            md += "> 🧠 **Thinking / Reasoning:**\n> " + r.replacingOccurrences(of: "\n", with: "\n> ") + "\n\n"
                        }
                        for notice in m.notices where !notice.isEmpty {
                            md += "> ℹ️ \(notice)\n\n"
                        }
                        for tc in m.toolCalls {
                            md += "> **tool** `\(tc.toolName)` (\(tc.status.rawValue))\n"
                            md += "> args: `\(tc.argumentsJson)`\n"
                            if let out = tc.resultOutput, !out.isEmpty {
                                let preview = out.count > 1200 ? String(out.prefix(1200)) + "…" : out
                                md += ">\n> ```\n> " + preview.replacingOccurrences(of: "\n", with: "\n> ") + "\n> ```\n"
                            }
                            md += "\n"
                        }
                        if !m.content.isEmpty {
                            md += "\(m.content)\n\n"
                        }
                        if let halt = m.haltText, !halt.isEmpty {
                            md += "**HALT** (\(m.haltReason ?? "stopped")): \(halt)\n\n"
                        }
                        md += "---\n\n"
                    }
                    try md.write(to: url, atomically: true, encoding: .utf8)

                case .json:
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    let data = try encoder.encode(session)
                    try data.write(to: url)

                case .html:
                    var html = """
                    <!DOCTYPE html>
                    <html>
                    <head>
                    <meta charset="utf-8">
                    <title>\(session.title)</title>
                    <style>
                    body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; max-width: 800px; margin: 40px auto; padding: 0 20px; line-height: 1.6; color: #1e1e2e; background: #fafafa; }
                    .msg { background: #ffffff; border: 1px solid #e2e8f0; border-radius: 8px; padding: 16px; margin-bottom: 20px; box-shadow: 0 1px 3px rgba(0,0,0,0.05); }
                    .user { border-left: 4px solid #6366f1; }
                    .agent { border-left: 4px solid #10b981; }
                    .meta { font-size: 0.85em; color: #64748b; margin-bottom: 10px; font-weight: 600; }
                    .reasoning { background: #f8fafc; border-left: 3px solid #f59e0b; padding: 10px 14px; margin-bottom: 12px; font-size: 0.9em; color: #475569; font-style: italic; }
                    pre { background: #1e1e2e; color: #cdd6f4; padding: 12px; border-radius: 6px; overflow-x: auto; }
                    </style>
                    </head>
                    <body>
                    <h1>\(session.title)</h1>
                    <p style="color: #64748b; font-size: 0.9em;">Exported from SwiftOpenWork on \(Date().formatted())</p>
                    <hr style="border: 0; border-top: 1px solid #e2e8f0; margin: 20px 0;">
                    """
                    for m in session.messages {
                        let isUser = m.role == .user
                        let sender = isUser ? "User" : "\(m.agentName ?? "Agent") (\(m.modelId ?? "LLM"))"
                        let cssClass = isUser ? "user" : "agent"
                        html += "<div class=\"msg \(cssClass)\">"
                        html += "<div class=\"meta\">\(sender) • \(m.timestamp.formatted())</div>"
                        if let r = m.reasoning, !r.isEmpty {
                            html += "<div class=\"reasoning\"><strong>🧠 Reasoning:</strong><br>\(r.replacingOccurrences(of: "\n", with: "<br>"))</div>"
                        }
                        let safeContent = m.content
                            .replacingOccurrences(of: "<", with: "&lt;")
                            .replacingOccurrences(of: ">", with: "&gt;")
                            .replacingOccurrences(of: "\n", with: "<br>")
                        html += "<div>\(safeContent)</div>"
                        html += "</div>"
                    }
                    html += "</body></html>"
                    try html.write(to: url, atomically: true, encoding: .utf8)
                }
                showToast("Exported session successfully!")
            } catch {
                showToast("Export failed: \(error.localizedDescription)")
            }
        }
    }
}
