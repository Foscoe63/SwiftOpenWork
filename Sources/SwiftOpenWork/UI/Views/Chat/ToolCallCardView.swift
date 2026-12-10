import SwiftUI
import SwiftOpenWorkCore
import SwiftOpenWorkEngine

public struct ToolCallCardView: View {
    let toolCall: ToolCallInfo
    let preferExpanded: Bool
    var appState: AppState?
    var onReviewTurn: (() -> Void)?
    @State private var isExpanded: Bool
    @ObservedObject private var liveOutput = LiveToolOutput.shared

    public init(
        toolCall: ToolCallInfo,
        preferExpanded: Bool = false,
        appState: AppState? = nil,
        onReviewTurn: (() -> Void)? = nil
    ) {
        self.toolCall = toolCall
        self.preferExpanded = preferExpanded
        self.appState = appState
        self.onReviewTurn = onReviewTurn
        let needsApproval = toolCall.status == .waitingApproval || toolCall.status == .pendingApproval
        _isExpanded = State(initialValue: preferExpanded || needsApproval)
    }

    private var needsApproval: Bool {
        toolCall.status == .waitingApproval || toolCall.status == .pendingApproval
    }

    private var isFileMutatingTool: Bool {
        let n = ToolCallRepair.canonicalName(toolCall.toolName)
        return ["file_write", "write_file", "edit_file", "file_edit", "multi_edit", "edit_file_multi",
                "file_delete", "file_move", "file_copy", "rename_symbol", "revert_changes",
                "setup_xcode_language_server"].contains(n)
    }

    private var diagnosticLinks: [DiagnosticLinkParser.Link] {
        guard let output = toolCall.resultOutput else { return [] }
        return DiagnosticLinkParser.links(in: output)
    }

    /// The note a `propose_team_memory` call filed, when the result carries its marker.
    private var proposedNote: (department: String, id: String)? {
        guard ToolCallRepair.canonicalName(toolCall.toolName) == "propose_team_memory",
              let output = toolCall.resultOutput else { return nil }
        return TeamNoteMarker.parse(output)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            cardBody
            // Accept or reject the note right where the agent proposed it.
            if let note = proposedNote, let appState {
                TeamNoteCard(appState: appState, department: note.department, factId: note.id)
            }
        }
    }

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: toolCall.status.icon)
                        .font(.system(size: 11))
                        .foregroundColor(statusColor)

                    Text(toolCall.toolName)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.primary)

                    Text("(\(toolCall.argumentsJson))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        // Wraps rather than being cut after one line; opening the card shows all of it.
                        .lineLimit(isExpanded ? nil : (needsApproval ? 3 : 2))
                        .multilineTextAlignment(.leading)

                    Spacer()

                    if toolCall.durationMs > 0 {
                        Text("\(Int(toolCall.durationMs))ms")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }

                    if !needsApproval {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(6)
            }
            .buttonStyle(.hitTestable)

            if needsApproval {
                approvalPrompt
            }

            if let diff = toolCall.fileDiff {
                inlineDiff(diff)
            } else if let diffs = toolCall.fileDiffs, !diffs.isEmpty {
                multiFileDiff(diffs)
            }

            if isFileMutatingTool,
               toolCall.status == .success || toolCall.status == .completed,
               let onReviewTurn {
                Button {
                    onReviewTurn()
                } label: {
                    Label("Review file changes", systemImage: "doc.badge.ellipsis")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if !diagnosticLinks.isEmpty, let appState {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(diagnosticLinks.prefix(6)) { link in
                        Button {
                            appState.revealDiagnostic(file: link.file, line: link.line)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.right.circle")
                                    .font(.system(size: 10))
                                Text(link.line.map { "\(link.file):\($0)" } ?? link.file)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.hitTestable)
                        .foregroundColor(ThemeColors.accent(for: appState.settings.accentColor))
                    }
                }
                .padding(.horizontal, 4)
            }

            if let tail = liveOutput.tail(for: toolCall.id) {
                liveTailView(tail)
            } else if isExpanded, let output = toolCall.resultOutput {
                Text(output)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.2))
                    .cornerRadius(6)
            }
        }
    }

    /// What the call changed, shown where the claim that it changed something is made.
    ///
    /// Collapsed cards get the +/− counts only. A reviewer scanning a turn wants to know which
    /// edits were large before deciding which to open; expanding every card to find that out is how
    /// people end up not reading any of them.
    private func inlineDiff(_ diff: InlineFileDiff) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    appState?.openInEditor(path: diff.path, line: diff.firstChangedLine)
                } label: {
                    Text(diffFileName(diff.path))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.primary)
                        .underline(appState != nil && diff.kind != .deleted, color: .secondary.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .buttonStyle(.hitTestable)
                .disabled(appState == nil || diff.kind == .deleted)
                .help("Open in the editor at the change")
                if diff.added > 0 {
                    Text("+\(diff.added)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.green)
                }
                if diff.removed > 0 {
                    Text("−\(diff.removed)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.red)
                }
                Spacer()
            }

            if isExpanded, !diff.lines.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.lines) { line in
                        diffLine(line)
                    }
                    if diff.truncated {
                        Text("…rest of the change not shown")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .padding(.top, 2)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.18))
                .cornerRadius(5)
            } else if isExpanded, diff.truncated {
                Text("Too large to diff here — open the file to review it.")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 4)
    }

    /// A call that changed several files: the totals collapsed, every file listed when expanded.
    ///
    /// Listing all of them is the point — a reviewer of a rename needs to see that it reached a
    /// file it should not have, which a card showing one file would hide.
    private func multiFileDiff(_ diffs: [InlineFileDiff]) -> some View {
        let added = diffs.reduce(0) { $0 + $1.added }
        let removed = diffs.reduce(0) { $0 + $1.removed }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("\(diffs.count) file\(diffs.count == 1 ? "" : "s")")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.primary)
                if added > 0 {
                    Text("+\(added)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.green)
                }
                if removed > 0 {
                    Text("−\(removed)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.red)
                }
                Spacer()
            }
            .padding(.horizontal, 4)

            if isExpanded {
                ForEach(diffs, id: \.path) { diff in
                    inlineDiff(diff)
                }
            }
        }
    }

    private func diffLine(_ line: InlineFileDiff.Line) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(diffGutter(line))
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 34, alignment: .trailing)
            Text(diffMarker(line) + line.text)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(diffTint(line))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 0.5)
        .background(diffBackground(line))
    }

    private func diffGutter(_ line: InlineFileDiff.Line) -> String {
        switch line.kind {
        case .added: return line.newNumber.map(String.init) ?? ""
        case .removed: return line.oldNumber.map(String.init) ?? ""
        case .context: return line.newNumber.map(String.init) ?? ""
        case .gap: return ""
        }
    }

    private func diffMarker(_ line: InlineFileDiff.Line) -> String {
        switch line.kind {
        case .added: return "+ "
        case .removed: return "− "
        case .context: return "  "
        case .gap: return ""
        }
    }

    private func diffTint(_ line: InlineFileDiff.Line) -> Color {
        switch line.kind {
        case .added: return .green
        case .removed: return .red
        case .context, .gap: return .secondary
        }
    }

    private func diffBackground(_ line: InlineFileDiff.Line) -> Color {
        switch line.kind {
        case .added: return Color.green.opacity(0.12)
        case .removed: return Color.red.opacity(0.12)
        case .context, .gap: return .clear
        }
    }

    private func diffFileName(_ path: String) -> String {
        guard let root = appState?.currentWorkspace.folderPath, !root.isEmpty else {
            return (path as NSString).lastPathComponent
        }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    /// The last few lines of a command that is still running.
    ///
    /// Shown whether or not the card is expanded: the whole point is that a four-minute build
    /// should not look identical to a hung one, and nobody expands a card to find that out.
    private func liveTailView(_ tail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
                Text("running")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            Text(tail)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.2))
        .cornerRadius(6)
    }

    private var workspaceRoot: String? {
        guard let appState else { return nil }
        return appState.workspaces.first { $0.id == appState.activeWorkspaceId }?.folderPath
    }

    /// The rule "Always allow" would save, or nil where an always-allow makes no sense: the
    /// guards that exist to ask every time (secret files, plan mode, new sites) are not offered.
    private var rememberableRule: PermissionRule? {
        guard let root = workspaceRoot, !root.isEmpty else { return nil }
        let canonical = ToolCallRepair.builtInCanonical(toolCall.toolName) ?? toolCall.toolName
        let askEveryTime: Set<String> = [
            "exit_plan_mode", "fetch_url", "file_read", "read_file", "document_extract", "extract_document",
            "read_pdf_or_image", "grep", "search_code", "code_search", "file_delete", "delete_file", "rm", "revert_changes",
        ]
        guard !askEveryTime.contains(canonical) else { return nil }
        return PermissionRules.suggestedRule(
            toolName: toolCall.toolName, argumentsJson: toolCall.argumentsJson, action: .allow, workspaceRoot: root
        )
    }

    /// What a shell command is and which risk signals it carries; nil for any other tool.
    private var shellRisk: ShellCommandRisk.Report? {
        let n = ToolCallRepair.canonicalName(toolCall.toolName)
        guard ["terminal_command", "run_command"].contains(n) || ["terminal_command", "run_command"].contains(toolCall.toolName),
              let data = toolCall.argumentsJson.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let command = dict["command"] as? String else { return nil }
        return ShellCommandRisk.scan(command, background: dict["background"] as? Bool ?? false)
    }

    private func shellRiskView(_ risk: ShellCommandRisk.Report) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(risk.action.rawValue).font(.system(size: 11, weight: .semibold))
            ForEach(risk.findings, id: \.signal) { f in
                (Text(f.title).fontWeight(.semibold) + Text(" — " + f.detail))
                    .font(.system(size: 11))
                    .foregroundColor(f.signal == .uncheckable ? .red : .orange)
            }
            if let clean = risk.cleanSummary {
                Text(clean).font(.system(size: 11)).foregroundColor(.secondary)
            }
        }
    }

    private var approvalPrompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reason = toolCall.approvalReason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            if let risk = shellRisk { shellRiskView(risk) }
            HStack(spacing: 8) {
                Button {
                    ToolApprovalManager.shared.resolve(callId: toolCall.id, approved: true)
                } label: {
                    Label("Approve", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)

                Button {
                    ToolApprovalManager.shared.resolve(callId: toolCall.id, approved: false)
                } label: {
                    Label("Reject", systemImage: "xmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .tint(.red)

                if let rule = rememberableRule {
                    Button {
                        if let root = workspaceRoot {
                            PermissionRules.remember(toolName: toolCall.toolName, argumentsJson: toolCall.argumentsJson, workspaceRoot: root)
                        }
                        ToolApprovalManager.shared.resolve(callId: toolCall.id, approved: true)
                    } label: {
                        Label("Always allow \(rule.pattern.map { "`\($0)`" } ?? rule.tool)", systemImage: "checkmark.seal")
                            .font(.system(size: 11))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .help("Approve this and stop asking for matching calls in this project. Saved to \(PermissionRules.relativePath).")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(6)
    }

    private var statusColor: Color {
        switch toolCall.status {
        case .running, .waitingApproval, .pendingApproval: return .orange
        case .success, .completed: return .green
        case .error, .failed: return .red
        }
    }
}
