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
    // MARK: - Artifacts Management
    public func saveArtifact(_ artifact: AutomationArtifact) {
        if let idx = artifacts.firstIndex(where: { $0.id == artifact.id }) {
            artifacts[idx] = artifact
        } else {
            artifacts.insert(artifact, at: 0)
        }
        persistence.saveArtifacts(artifacts)
    }

    public func deleteArtifact(_ artifact: AutomationArtifact) {
        artifacts.removeAll(where: { $0.id == artifact.id })
        persistence.saveArtifacts(artifacts)
        showToast("Artifact deleted")
    }

    public func createArtifactFromAutomation(_ automation: Automation) {
        let agent = agents.first(where: { $0.id == automation.targetAgentId }) ?? currentAgent
        let provider = currentProvider
        let model = currentModel
        let ws = workspaces.first(where: { $0.id == automation.workspaceId }) ?? currentWorkspace

        showToast("Executing automation: \(automation.name)...")

        let prompt = """
        \(automation.promptTemplate)

        Please synthesize a structured executive artifact (such as a Morning Brief, Project Status Digest, or Report).
        Format in rich Markdown with clean sections, emojis, and clear takeaways.
        """

        Task { [weak self] in
            let autoAccumulator = SubAgentAccumulator()
            var failure: Error?
            do {
                try await ProviderRouter.shared.stream(
                    provider: provider,
                    model: model,
                    systemPrompt: agent.systemPrompt,
                    messages: [ChatMessage(sessionId: "auto-\(automation.id)", role: .user, content: prompt)],
                    temperature: agent.temperature,
                    maxTokens: 2048,
                    reasoningEffort: .off,
                    tools: []
                ) { chunk in
                    Task { @MainActor in
                        if !chunk.deltaText.isEmpty {
                            autoAccumulator.append(chunk.deltaText)
                        }
                    }
                }
            } catch {
                // The provider call failed. Filing a report that says the pipeline is "healthy"
                // would be a fabricated success — the artifact must say what actually happened.
                failure = error
            }

            let produced = autoAccumulator.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let succeeded = failure == nil && !produced.isEmpty
            let synthesized: String
            if succeeded {
                synthesized = autoAccumulator.text
            } else {
                let cause = failure?.localizedDescription ?? "the model returned nothing."
                synthesized = """
                # ⚠️ \(automation.name) did not run
                *Timestamp: \(Date().formatted())*

                \(automation.description)

                This automation failed: \(cause)

                No report was generated. Nothing below this line was produced by the agent.
                """
            }

            let artifact = AutomationArtifact(
                workspaceId: ws.id,
                automationId: automation.id,
                agentId: agent.id,
                agentName: agent.name,
                title: "\(automation.name) - \(Date().formatted(date: .abbreviated, time: .shortened))",
                subtitle: "Automated report from \(agent.name)",
                category: .report,
                content: synthesized,
                format: "markdown",
                sourceTrigger: "Automation: \(automation.name)"
            )

            await MainActor.run {
                guard let self else { return }
                self.saveArtifact(artifact)
                self.recordAutomationRun(
                    id: automation.id,
                    succeeded: succeeded,
                    summary: succeeded
                        ? "Generated artifact: \(artifact.title)"
                        : "Failed: \(failure?.localizedDescription ?? "the model returned nothing.")"
                )
                self.showToast(succeeded
                    ? "🎉 Generated Artifact for '\(automation.name)'"
                    : "⚠️ '\(automation.name)' failed — see the artifact for why")
            }
        }
    }

    /// Record the outcome of an automation run.
    ///
    /// One place, so a run started from the UI, a schedule or a Shortcut cannot disagree about what
    /// "success" means — and so a failure can never be filed as a success by a path that forgot.
    public func recordAutomationRun(id: String, succeeded: Bool, summary: String) {
        guard let idx = automations.firstIndex(where: { $0.id == id }) else { return }
        var updated = automations[idx]
        updated.lastRunAt = Date()
        updated.lastStatus = succeeded ? "success" : "failed"
        updated.lastResultSummary = summary
        automations[idx] = updated
        persistence.saveAutomations(automations)
    }

    /// Record that a run has started. Status is "running", not "success".
    ///
    /// Every trigger used to record `succeeded: true` with "Started by…" at the start, to claim
    /// `lastRunAt` so a crashing run cannot re-fire every tick. The claim is right; the status was
    /// not. A run that never finished — the app quit, the process was a test host that exited in
    /// a second — stayed "success" forever, and its session was a prompt with no reply. On this
    /// machine that was 25 sessions, each one filed as a success.
    public func recordAutomationRunStarted(id: String, summary: String, sessionId: String? = nil) {
        guard let idx = automations.firstIndex(where: { $0.id == id }) else { return }
        var updated = automations[idx]
        updated.lastRunAt = Date()
        updated.lastStatus = "running"
        updated.lastResultSummary = summary
        if let sessionId { updated.lastSessionId = sessionId }
        automations[idx] = updated
        persistence.saveAutomations(automations)
    }

    public func recordAutomationSession(id: String, sessionId: String) {
        guard let idx = automations.firstIndex(where: { $0.id == id }) else { return }
        automations[idx].lastSessionId = sessionId
        persistence.saveAutomations(automations)
    }

    /// At launch nothing is running, so a run still marked "running" is one the app quit during.
    /// Say so on the card and on its session, instead of leaving a prompt with no reply that
    /// looks like a run which answered nothing.
    ///
    /// Launch only — `loadAll` is also called by Settings while a run may be in flight.
    func recoverInterruptedAutomationRuns() {
        let recovered = Self.recoveringInterruptedRuns(automations: automations, sessions: sessions)
        if recovered.automations != automations {
            automations = recovered.automations
            persistence.saveAutomations(automations)
        }
        if recovered.sessions != sessions {
            sessions = recovered.sessions
            persistence.saveSessions(sessions)
        }
    }

    /// A loop left `running` by a quit has nothing driving it. Say so instead of showing a spinner
    /// on a run that no longer exists.
    func recoverInterruptedLoops() {
        var changed = false
        for index in loops.indices where loops[index].state == .running {
            loops[index].state = .idle
            loops[index].lastOutcome = "Did not finish: the app quit while this loop was running."
            for s in loops[index].steps.indices where loops[index].steps[s].state == .working || loops[index].steps[s].state == .checking {
                loops[index].steps[s].state = .pending
            }
            changed = true
        }
        if changed { persistence.saveLoops(loops) }
    }

    /// Insert or replace a loop, and write it to disk.
    public func saveLoop(_ loop: AgentLoop) {
        if let index = loops.firstIndex(where: { $0.id == loop.id }) {
            loops[index] = loop
        } else {
            loops.insert(loop, at: 0)
        }
        persistence.saveLoops(loops)
    }

    public func deleteLoop(_ loop: AgentLoop) {
        LoopRunner.shared.stop(loopId: loop.id, appState: self)
        loops.removeAll { $0.id == loop.id }
        persistence.saveLoops(loops)
    }

    /// Pure, so the rule is testable without the real data directory the test host runs on.
    nonisolated static func recoveringInterruptedRuns(
        automations: [Automation],
        sessions: [Session]
    ) -> (automations: [Automation], sessions: [Session]) {
        var automations = automations
        var sessions = sessions
        for index in automations.indices where automations[index].lastStatus == "running" {
            automations[index].lastStatus = "interrupted"
            automations[index].lastResultSummary = "Did not finish: the app quit while this run was in progress."
            if let sessionId = automations[index].lastSessionId,
               let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
               !sessions[sIdx].title.hasSuffix(interruptedTitleSuffix) {
                sessions[sIdx].title += interruptedTitleSuffix
            }
        }
        return (automations, sessions)
    }

    nonisolated static let interruptedTitleSuffix = " (interrupted)"

    /// Sound the end of a turn, if the user asked for it.
    ///
    /// The setting existed and nothing read it. Only when the app is in the background: a chime
    /// for something the user is already watching happen is noise, and the reason to want one is
    /// that a local model can take minutes.
    func announceTurnFinished() {
        let duration = turnStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        turnStartedAt = nil

        guard settings.playNotificationSounds else { return }
        // Tests finish a turn every second or so; they must not chime on the developer's Mac.
        guard !AppIdentity.isHostedByTests else { return }
        guard !NSApplication.shared.isActive else { return }
        NSSound(named: "Glass")?.play()

        // A chime says "something happened"; it cannot say which session, and it is gone the
        // moment it ends. The banner is what survives ten minutes away from the desk.
        let last = currentSession?.messages.last { $0.role == .assistant }
        if let notice = TurnCompletionNotifier.notice(
            enabled: settings.playNotificationSounds,
            appIsActive: NSApplication.shared.isActive,
            failed: last?.isError ?? false,
            duration: duration,
            sessionTitle: currentSession?.title ?? "",
            summary: last?.content
        ) {
            TurnCompletionNotifier.post(notice)
        }
    }
}
