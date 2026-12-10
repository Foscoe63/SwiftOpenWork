import Foundation
import AppKit
import SwiftOpenWorkCore
import SwiftOpenWorkStorage

public struct ToolExecutionResult: Sendable {
    public var success: Bool
    public var output: String
    public var error: String?
    public var durationMs: Double
    public var createdSubAgentTask: SubAgentTask?
    public var createdAgentMessage: AgentMessage?
    /// Absolute paths to images this tool produced, to be attached to the tool result so the
    /// model actually receives them. A tool that returns only a file path describes a picture
    /// the model cannot see.
    public var producedImages: [String]
    /// When set, replace the session's sticky todo checklist (from `todo_write`).
    public var sessionTodos: [SessionTodoItem]?
    /// What this call did to the file it edited, for the card to show without opening anything.
    public var fileDiff: InlineFileDiff?
    /// The same for a call that edited several files, such as `rename_symbol`.
    public var fileDiffs: [InlineFileDiff]?

    public init(
        success: Bool,
        output: String,
        error: String? = nil,
        durationMs: Double = 0,
        createdSubAgentTask: SubAgentTask? = nil,
        createdAgentMessage: AgentMessage? = nil,
        producedImages: [String] = [],
        sessionTodos: [SessionTodoItem]? = nil,
        fileDiff: InlineFileDiff? = nil,
        fileDiffs: [InlineFileDiff]? = nil
    ) {
        self.success = success
        self.output = output
        self.error = error
        self.durationMs = durationMs
        self.createdSubAgentTask = createdSubAgentTask
        self.createdAgentMessage = createdAgentMessage
        self.producedImages = producedImages
        self.sessionTodos = sessionTodos
        self.fileDiff = fileDiff
        self.fileDiffs = fileDiffs
    }
}

public final class ToolExecutionEngine: @unchecked Sendable {
    public static let shared = ToolExecutionEngine()

    let fileManager = FileManager.default

    private init() {}

    public static func defaultEnvironment(custom: [String: String] = [:]) -> [String: String] {
        var env = ShellEnvironment.standard(custom: custom)
        if env["DEVELOPER_DIR"] == nil, let xcode = xcodeOverride {
            env["DEVELOPER_DIR"] = xcode
        }
        return env
    }

    /// Resolved once: which Xcodes are installed does not change under a running app often enough
    /// to pay a directory scan on every shell command.
    static let xcodeOverride = ExecutableLocator().xcodeDeveloperDirectoryOverride()

    /// Run a tool, logging the call and its result when verbose logging is on.
    ///
    /// The wrapper exists because `performExecute` returns from a couple of dozen places; the
    /// "Verbose Logging" switch promises "tool execution payloads" by name, and threading a log
    /// call through every exit is how one of them ends up missing it.
    /// Where perception artefacts land: inside the workspace, so they are reviewable and are
    /// swept up by the same cleanup as anything else the agent writes.
    public static func perceptionDirectory(for workspace: Workspace) -> URL {
        URL(fileURLWithPath: workspace.folderPath)
            .appendingPathComponent(".swiftopenwork/screenshots", isDirectory: true)
    }

    /// The media type for an image path, so an attachment built here looks like one built by the
    /// composer. `ImageTransport.isImage` keys off this, and a wrong type makes the image vanish
    /// silently on the way to the provider rather than fail loudly.
    public static func imageMimeType(forPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "tiff", "tif": return "image/tiff"
        case "webp": return "image/webp"
        case "bmp": return "image/bmp"
        default: return "image/png"
        }
    }

    /// Collects streamed deltas from a non-isolated callback.
    ///
    /// `SubAgentAccumulator` is `@MainActor`, and `ProviderRouter.stream`'s `onChunk` is
    /// `@Sendable` and nonisolated — hopping to the main actor per token to append a string would
    /// put the UI behind the token rate.
    public final class StreamTextAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = ""

        public init() {}

        public func append(_ text: String) {
            lock.lock(); buffer += text; lock.unlock()
        }

        public var text: String {
            lock.lock(); defer { lock.unlock() }
            return buffer
        }
    }

    public static func failure(_ message: String, _ startTime: CFAbsoluteTime) -> ToolExecutionResult {
        ToolExecutionResult(
            success: false,
            output: "",
            error: message,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
    }

    /// `callId` is the tool call this execution belongs to, when there is one. It only exists so a
    /// long-running command can stream its output back to the card that is showing the spinner.
    public func execute(
        toolName: String,
        argumentsJson: String,
        workspace: Workspace,
        currentAgent: Agent,
        callId: String? = nil
    ) async -> ToolExecutionResult {
        // A tool a mod registered is answered by the mod. Every other call passes through the mods'
        // `tool.call` hooks, which may refuse it or rewrite its result; with no mod listening this
        // is a direct call.
        let mods = await ModHost.shared
        if await mods.isModTool(toolName) {
            return await mods.callModTool(toolName, argumentsJson: argumentsJson, callId: callId)
        }
        return await mods.wrapToolCall(toolName: toolName, argumentsJson: argumentsJson, callId: callId) {
            await self.executeThroughHooks(toolName: toolName, argumentsJson: argumentsJson, workspace: workspace, currentAgent: currentAgent, callId: callId)
        }
    }

    func executeThroughHooks(
        toolName: String,
        argumentsJson: String,
        workspace: Workspace,
        currentAgent: Agent,
        callId: String? = nil
    ) async -> ToolExecutionResult {
        AppLog.verbose(.tools, "call \(toolName) args=\(AppLog.truncated(argumentsJson))")
        // Execution scope and argument validation, before any rule, hook or handler. A call to a
        // tool that was not offered with this request, or with arguments the schema rejects, is
        // answered with an error the model can fix; nothing runs.
        if let scope = AgentRunContext.current?.scope {
            let promoted = await MCPPromotedToolRegistry.shared.lookup(toolName) != nil
            if let refusal = scope.refusal(toolName: toolName, promoted: promoted) {
                AuditLog.shared.toolCall(sessionId: AgentRunContext.current?.sessionId, tool: toolName, argumentsJson: argumentsJson,
                                         decision: .deniedByRule, success: false, note: "outside the request's tool scope")
                return Self.failure(refusal, CFAbsoluteTimeGetCurrent())
            }
            if !promoted {
                let parsed = (try? JSONSerialization.jsonObject(with: Data(argumentsJson.utf8))) as? [String: Any] ?? [:]
                let canonical = ToolCallRepair.canonicalName(toolName)
                if let invalid = scope.argumentError(toolName: toolName, arguments: ToolCallRepair.normalizeArguments(tool: canonical, parsed)) {
                    return Self.failure(invalid, CFAbsoluteTimeGetCurrent())
                }
            }
        }
        // Standing rules and hooks are enforced here, at the one place every tool call passes —
        // sub-agents, calls started early in parallel and Shortcuts runs included — so none of
        // them can be a way around a rule.
        if let verdict = PermissionRules.verdict(toolName: toolName, argumentsJson: argumentsJson, workspaceRoot: workspace.folderPath),
           verdict.action == .deny {
            AuditLog.shared.toolCall(sessionId: AgentRunContext.current?.sessionId, tool: toolName, argumentsJson: argumentsJson,
                                     decision: .deniedByRule, success: false, note: verdict.explanation)
            return Self.failure("Blocked: \(verdict.explanation) Do not retry this call; choose another approach or say what you could not do.", CFAbsoluteTimeGetCurrent())
        }
        let hookInput: [String: Any] = [
            "tool_input": (try? JSONSerialization.jsonObject(with: Data(argumentsJson.utf8))) ?? [:],
        ]
        let sessionId = AgentRunContext.current?.sessionId
        let pre = await ToolHooks.run(
            .preToolUse, toolName: toolName, input: hookInput,
            workspaceRoot: workspace.folderPath, sessionId: sessionId
        )
        if let reason = pre.blockReason {
            AuditLog.shared.toolCall(sessionId: sessionId, tool: toolName, argumentsJson: argumentsJson,
                                     decision: .blockedByHook, success: false, note: reason)
            return Self.failure("Blocked by a hook: \(reason)", CFAbsoluteTimeGetCurrent())
        }
        // Read the target before the call so the card can show what the call did, not merely that
        // it succeeded. Taken here rather than inside each case so every edit tool gets it alike.
        let diffTarget = Self.diffTarget(toolName: toolName, argumentsJson: argumentsJson, workspace: workspace)
        let before = diffTarget.map { Self.readForDiff($0) } ?? nil
        var result = await performExecute(
            toolName: toolName,
            argumentsJson: argumentsJson,
            workspace: workspace,
            currentAgent: currentAgent,
            callId: callId
        )
        if result.success, let target = diffTarget {
            result.fileDiff = InlineFileDiff.between(
                before: before,
                after: Self.readForDiff(target),
                path: target
            )
        }
        if result.success {
            let changed = Self.changedPaths(toolName: toolName, argumentsJson: argumentsJson, workspace: workspace, result: result)
            if !changed.paths.isEmpty {
                // Running language servers would otherwise answer from the old text until the
                // file-system event arrives, and an agent often edits and then queries at once.
                await LanguageServerPool.shared.filesChanged(changed.paths, created: changed.created)
                if Self.editToolNames.contains(ToolCallRepair.canonicalName(toolName)) {
                    // Instructions say to check an edit; smaller models often do not. When a
                    // server is already warm, its verdict rides along with the edit for free.
                    var reports: [String] = []
                    for path in changed.paths.prefix(3) {
                        if let report = await CodeIntelligence.errorsAfterEdit(path: path, workspaceRoot: workspace.folderPath) {
                            reports.append(report)
                        }
                    }
                    if !reports.isEmpty {
                        result.output += "\n\n" + reports.joined(separator: "\n")
                    }
                }
            }
        }
        AppLog.verbose(
            .tools,
            "result \(toolName) success=\(result.success) ms=\(Int(result.durationMs)) "
                + (result.error.map { "error=\($0) " } ?? "")
                + "output=\(AppLog.truncated(result.output))"
        )
        AuditLog.shared.toolCall(
            sessionId: sessionId, tool: toolName, argumentsJson: argumentsJson,
            decision: ApprovedCalls.wasApproved(callId) ? .approved : .automatic,
            success: result.success, durationMs: result.durationMs, note: result.error
        )
        var postInput = hookInput
        postInput["tool_response"] = [
            "success": result.success,
            "output": String(result.output.prefix(20_000)),
            "error": result.error ?? "",
        ] as [String: Any]
        let post = await ToolHooks.run(
            .postToolUse, toolName: toolName, input: postInput,
            workspaceRoot: workspace.folderPath, sessionId: sessionId
        )
        let hookNotes = pre.context + post.context + pre.notices.map { "[hook] " + $0 } + post.notices.map { "[hook] " + $0 }
        if !hookNotes.isEmpty {
            result.output += "\n\n[Hook feedback]\n" + hookNotes.joined(separator: "\n")
        }
        // ai-memory: forward tool activity for long-term memory capture.
        AIMemoryHooks.shared.noteToolUse(
            cwd: workspace.folderPath,
            toolName: toolName,
            input: argumentsJson,
            output: result.output,
            success: result.success
        )
        return result
    }

    /// Write `buildServer.json` for an Xcode project so sourcekit-lsp gets its build settings, and
    /// build the scheme when there is no build to take settings and an index from.
    func setUpXcodeLanguageServer(
        dict: [String: Any], workspace: Workspace, settings: AppSettings, startTime: Double, callId: String?
    ) async -> ToolExecutionResult {
        func failure(_ message: String) -> ToolExecutionResult {
            ToolExecutionResult(success: false, output: "", error: message, durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000)
        }
        let raw = (dict["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? workspace.folderPath
        let directory = raw.hasPrefix("/") ? raw : (workspace.folderPath as NSString).appendingPathComponent(raw)
        if let denial = sandboxDenial(for: directory, workspace: workspace, settings: settings, startTime: startTime) {
            return denial
        }
        guard let container = BuildDiagnostics.xcodeContainer(at: directory) else {
            return failure("No .xcodeproj or .xcworkspace in \(raw). Pass `path`: the folder that contains it.")
        }
        if FileManager.default.fileExists(atPath: (directory as NSString).appendingPathComponent("Package.swift")) {
            return failure("\(raw) has a Package.swift, which sourcekit-lsp reads directly. No setup is needed; ask the code-intelligence tools directly.")
        }
        let locator = ExecutableLocator()
        guard let buildServer = locator.executable(named: "xcode-build-server") else {
            return failure("xcode-build-server is not installed. \(XcodeBuildServer.installHint)")
        }
        let developerDirectory = locator.sourceKitInXcode()?.1
        let scheme = (dict["scheme"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? container.scheme
        let relative = CodeIntelligence.relativePath(directory, workspaceRoot: workspace.folderPath)
        let configPath = (directory as NSString).appendingPathComponent("buildServer.json")
        let before = Self.readForDiff(configPath)

        let config = await runProcess(
            command: XcodeBuildServer.configCommand(executable: buildServer, developerDirectory: developerDirectory,
                                                    flag: container.flag, container: container.name, scheme: scheme),
            cwd: directory, timeoutSeconds: 180, callId: callId
        )
        guard config.exitCode == 0, let configuration = XcodeBuildServer.configuration(at: directory) else {
            let tail = config.output.split(separator: "\n").suffix(12).joined(separator: "\n")
            return failure("xcode-build-server could not configure scheme '\(scheme)' (exit \(config.exitCode)). Check the scheme name; xcodebuild -list shows the real ones.\n\(tail)")
        }

        let shownPath = LanguageServerCatalog.standardized(directory) == LanguageServerCatalog.standardized(workspace.folderPath)
            ? "buildServer.json" : relative + "/buildServer.json"
        var lines = ["Wrote \(shownPath) for scheme '\(scheme)' (\(container.name))."]
        let hasBuild = configuration.buildRoot.flatMap { XcodeBuildServer.latestBuildLog(buildRoot: $0) } != nil
        let requested = dict["build"] as? Bool
        var buildFailed = false
        if requested == true || (requested == nil && !hasBuild) {
            let build = await runProcess(
                command: XcodeBuildServer.buildCommand(developerDirectory: developerDirectory, flag: container.flag,
                                                       container: container.name, scheme: scheme),
                cwd: directory, timeoutSeconds: 1800, callId: callId
            )
            if build.exitCode == 0 {
                lines.append("Built '\(scheme)', so the index is current.")
            } else {
                buildFailed = true
                let tail = build.output.split(separator: "\n").suffix(15).joined(separator: "\n")
                lines.append("The build failed (exit \(build.exitCode)\(build.timedOut ? ", timed out" : "")). Files that did not compile have no settings or index entries until it succeeds:\n\(tail)")
            }
        } else if !hasBuild {
            lines.append("Not built (build=false). There is no index until the scheme is built.")
        } else {
            lines.append("Used the existing build.")
        }

        // A server already running for this folder started without the build server.
        await LanguageServerPool.shared.shutdown(under: directory)
        lines.append(XcodeBuildServer.note(for: XcodeBuildServer.freshness(root: directory, configuration: configuration)))
        lines.append("buildServer.json holds absolute paths for this machine. Add it to .gitignore rather than committing it.")

        var result = ToolExecutionResult(
            success: !buildFailed,
            output: lines.joined(separator: "\n"),
            error: buildFailed ? "Configured, but the build failed; see the output." : nil,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
        if let diff = InlineFileDiff.between(before: before, after: Self.readForDiff(configPath), path: configPath) {
            result.fileDiffs = [diff]
        }
        return result
    }

    /// Indexing progress for a code-intelligence call, shown on its card while it waits.
    public static func languageServerProgress(callId: String?) -> CodeIntelligence.ProgressHandler? {
        guard let callId else { return nil }
        return { line in LiveToolOutput.note(line, callId: callId) }
    }

    public struct ArgumentProblem: Error {
        public var text: String
    }

    /// Where a code-intelligence tool call points, or what is missing from its arguments.
    public static func codeTarget(from dict: [String: Any], toolName: String) -> Result<CodeIntelligence.Target, ArgumentProblem> {
        guard let path = ((dict["path"] as? String) ?? (dict["file"] as? String)), !path.isEmpty else {
            return .failure(ArgumentProblem(text: "\(toolName) requires `path`, `line` and `symbol` — the file, the 1-based line, and the name as written on that line."))
        }
        guard let line = intArgument(dict["line"]) else {
            return .failure(ArgumentProblem(text: "\(toolName) requires `line`, the 1-based line where the symbol appears."))
        }
        let symbol = ((dict["symbol"] as? String) ?? (dict["name"] as? String))?.trimmingCharacters(in: .whitespaces)
        let column = intArgument(dict["column"])
        guard (symbol?.isEmpty == false) || column != nil else {
            return .failure(ArgumentProblem(text: "\(toolName) requires `symbol`, the name as written on line \(line)."))
        }
        return .success(CodeIntelligence.Target(path: path, line: line, symbol: symbol?.isEmpty == true ? nil : symbol, column: column))
    }

    /// Local models send numbers as strings often enough to accept both.
    /// The `items` of a `todo_write` call, or nil when the call did not send a list.
    ///
    /// Accepts the list as an array, as a JSON string of one (local models do both), or under
    /// `todos`. An absent key is nil, not empty — the difference between "clear" and "forgot".
    public static func todoItems(from dict: [String: Any]) -> [[String: Any]]? {
        for key in ["items", "todos"] {
            if let list = dict[key] as? [[String: Any]] { return list }
            if let text = dict[key] as? String,
               let data = text.data(using: .utf8),
               let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                return list
            }
        }
        return nil
    }

    /// `"80.0"` and `80.0` count too: a real export showed a local model sending
    /// `"offset":"80.0"`, which `Int(_:)` rejects, so the window was dropped and the whole file
    /// came back from line 1 — the model then asked again, and again.
    /// A boolean the model may have sent as `true`, `"true"` or `1`.
    public static func boolArgument(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let string = value as? String {
            switch string.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        }
        return nil
    }

    public static func intArgument(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let double = value as? Double, double.isFinite, double == double.rounded() { return Int(double) }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespaces)
            if let int = Int(trimmed) { return int }
            if let double = Double(trimmed), double.isFinite, double == double.rounded() { return Int(double) }
        }
        return nil
    }

    /// Files a successful call may have written, for language servers to re-read, and which of
    /// them are new.
    public static func changedPaths(toolName: String, argumentsJson: String, workspace: Workspace, result: ToolExecutionResult) -> (paths: [String], created: Set<String>) {
        var paths: [String] = []
        var created = Set<String>()
        if let target = diffTarget(toolName: toolName, argumentsJson: argumentsJson, workspace: workspace) {
            paths.append(target)
            if result.fileDiff?.kind == .created { created.insert(target) }
        }
        let canonicalName = ToolCallRepair.canonicalName(toolName)
        if ["file_move", "file_copy"].contains(canonicalName),
           let data = argumentsJson.data(using: .utf8),
           let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let dict = ToolCallRepair.normalizeArguments(tool: canonicalName, parsed)
            for key in ["source", "destination", "from", "to"] {
                if let raw = dict[key] as? String, !raw.isEmpty {
                    let path = raw.hasPrefix("/") ? raw : (workspace.folderPath as NSString).appendingPathComponent(raw)
                    paths.append(path)
                    if key == "destination" || key == "to" { created.insert(path) }
                }
            }
        }
        for diff in result.fileDiffs ?? [] {
            paths.append(diff.path)
            if diff.kind == .created { created.insert(diff.path) }
        }
        return (paths, created)
    }

    /// The one file a call is about to change, when a single-file diff makes sense for it.
    ///
    /// Tools that touch several files are left out on purpose: a card showing one of the eleven
    /// files they changed would be worse than showing none. `rename_symbol` reports its whole set
    /// through `fileDiffs` instead; `terminal_command` and `revert_changes` cannot know theirs up
    /// front, and the turn review sheet covers them.
    public static func diffTarget(toolName: String, argumentsJson: String, workspace: Workspace) -> String? {
        let singleFileTools: Set<String> = [
            "file_write", "write_file", "create_file", "save_file",
            "edit_file", "file_edit",
            "multi_edit", "edit_file_multi",
            "file_delete", "delete_file", "rm",
        ]
        let canonical = ToolCallRepair.canonicalName(toolName)
        guard singleFileTools.contains(canonical) else { return nil }
        guard let data = argumentsJson.data(using: .utf8),
              let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        // Same repair the dispatcher applied, so `file_path` (or `bash`-style spellings) still
        // yield a diff card and a checkpoint target.
        let dict = ToolCallRepair.normalizeArguments(tool: canonical, parsed)
        let keys = ["path", "filename", "filepath", "file"]
        guard let raw = keys.compactMap({ dict[$0] as? String }).first(where: { !$0.isEmpty }) else {
            return nil
        }
        return raw.hasPrefix("/") ? raw : (workspace.folderPath as NSString).appendingPathComponent(raw)
    }

    /// nil for a file that is absent, and also for one that is binary or unreadable — a diff that
    /// treated an unreadable file as empty would claim the call deleted every line of it.
    /// For `fetch_url`: no shared cookies with anything else, and no redirect from a public page
    /// into the local network (`WebFetchPolicy.allowsRedirect`).
    static let fetchSession = URLSession(
        configuration: .ephemeral,
        delegate: WebFetchRedirectGuard(),
        delegateQueue: nil
    )

    /// Tools that write file contents, whose results carry a warm language server's errors.
    static let editToolNames: Set<String> = [
        "file_write", "write_file", "create_file", "save_file",
        "edit_file", "file_edit", "multi_edit", "edit_file_multi",
    ]

    static func readForDiff(_ path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    func performExecute(
        toolName: String,
        argumentsJson: String,
        workspace: Workspace,
        currentAgent: Agent,
        callId: String? = nil
    ) async -> ToolExecutionResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        
        guard let data = argumentsJson.data(using: .utf8),
              let rawDict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "Invalid arguments JSON",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }

        let settings = PersistenceManager.shared.loadSettings()
        let mcpAdvertisedNames = await MCPClientManager.shared.advertisedToolNames()

        // A tool promoted from a meta-tool catalog this turn: the model calls it directly, we
        // rewrite it back into the dispatcher call the server actually accepts.
        if let promoted = await MCPPromotedToolRegistry.shared.lookup(toolName) {
            let enabled = settings.mcpServers.filter(\.isEnabled)
            guard let server = enabled.first(where: { $0.id == promoted.serverId }) else {
                return Self.mcpFailure(
                    MCPToolRouting.unknownServerMessage(requested: promoted.serverName, enabled: enabled),
                    startTime: startTime
                )
            }
            let output = await MCPClientManager.shared.dispatchToolCall(
                serverConfig: server,
                serverIdentifier: server.name,
                toolName: promoted.executeTool,
                arguments: MCPCatalogPromote.dispatchArguments(for: promoted, raw: rawDict),
                workspace: workspace
            )
            return Self.mcpResult(output, startTime: startTime)
        }

        // Namespaced MCP tools: mcp__{serverId}__{toolName}
        if let parsed = MCPNamespacedTool.parse(toolName) {
            let enabled = settings.mcpServers.filter(\.isEnabled)
            let advertised = await MCPClientManager.shared.advertisedToolNames()
            switch MCPToolRouting.resolveServer(
                requested: parsed.serverId,
                toolName: toolName,
                enabled: enabled,
                advertised: advertised
            ) {
            case .resolved(let server):
                let output = await MCPClientManager.shared.dispatchToolCall(
                    serverConfig: server,
                    serverIdentifier: server.name,
                    toolName: parsed.toolName,
                    arguments: rawDict,
                    workspace: workspace
                )
                return Self.mcpResult(output, startTime: startTime)
            case .failed(let message):
                return Self.mcpFailure(message, startTime: startTime)
            }
        }

        // One repair layer for what models actually emit: alias names (`read`, `bash`), wrapper
        // prefixes, alternative argument keys, "true" for true. See ToolCallRepair. A real MCP tool
        // of the same name wins over our loose aliases.
        let advertisedSet = Set(mcpAdvertisedNames.values.flatMap { $0 })
        let toolName = ToolCallRepair.resolve(toolName, mcpAdvertised: advertisedSet)
        let dict = ToolCallRepair.normalizeArguments(tool: toolName, rawDict)

        // Built-in tools live in Tools/Handlers/, one method per tool, found by name.
        if let handler = ToolHandlerRegistry.handlers[toolName] {
            let touched = Self.fileReadTracking(tool: toolName, dict: dict, workspace: workspace)
            if let touched, touched.isEdit, settings.requireReadBeforeEdit,
               let sessionId = AgentRunContext.current?.sessionId,
               let problem = FileReadLedger.shared.problem(sessionId: sessionId, path: touched.fullPath) {
                return ToolExecutionResult(
                    success: false, output: "",
                    error: FileReadLedger.message(for: problem, tool: toolName, path: touched.displayPath),
                    durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                )
            }
            let result = await handler(self, ToolCall(
                toolName: toolName, dict: dict, argumentsJson: argumentsJson, workspace: workspace,
                currentAgent: currentAgent, settings: settings, startTime: startTime, callId: callId
            ))
            if result.success, let touched, let sessionId = AgentRunContext.current?.sessionId {
                FileReadLedger.shared.note(sessionId: sessionId, path: touched.fullPath)
            }
            return result
        }

        // Not a built-in. The only legitimate way to get here is an MCP tool the model named
        // without its namespace — so resolve it against the advertised catalogs, and require
        // an unambiguous owner. Anything else is an error: a tool that did not run must never
        // report that it ran.
        let enabledServers = settings.mcpServers.filter(\.isEnabled)
        let advertised = await MCPClientManager.shared.advertisedToolNames()

        // Dot notation (`server.tool_name`) still has to name a real server.
        let dotComponents = toolName.components(separatedBy: ".")
        if dotComponents.count == 2, !dotComponents[0].isEmpty, !dotComponents[1].isEmpty {
            switch MCPToolRouting.resolveServer(
                requested: dotComponents[0],
                toolName: dotComponents[1],
                enabled: enabledServers,
                advertised: advertised
            ) {
            case .resolved(let server):
                let output = await MCPClientManager.shared.dispatchToolCall(
                    serverConfig: server,
                    serverIdentifier: server.name,
                    toolName: dotComponents[1],
                    arguments: dict,
                    workspace: workspace
                )
                return Self.mcpResult(output, startTime: startTime)
            case .failed(let message):
                return Self.mcpFailure(message, startTime: startTime)
            }
        }

        if let owned = MCPToolRouting.serverOwning(
            tool: toolName,
            servers: enabledServers,
            advertised: advertised
        ) {
            let output = await MCPClientManager.shared.dispatchToolCall(
                serverConfig: owned.server,
                serverIdentifier: owned.server.name,
                toolName: owned.tool,
                arguments: dict,
                workspace: workspace
            )
            return Self.mcpResult(output, startTime: startTime)
        }

        // Nothing owns it: a misspelled or invented built-in. Say what the nearest real tools
        // are; the MCP-only wording sent models hunting through servers that don't exist.
        let serverSummary = enabledServers.isEmpty
            ? nil
            : enabledServers.map { "\($0.name) (`\($0.id)`)" }.joined(separator: ", ")
        return Self.mcpFailure(
            ToolCallRepair.unknownToolMessage(toolName, mcpServerSummary: serverSummary),
            startTime: startTime
        )
    }

    // MARK: - MCP result plumbing

    /// Wrap an MCP dispatch result, honouring the failure classifier rather than assuming success.
    static func mcpResult(_ output: String, startTime: Double) -> ToolExecutionResult {
        let failed = MCPFailureClassifier.failed(text: output)
        return ToolExecutionResult(
            success: !failed,
            output: output,
            error: failed ? output : nil,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000,
            producedImages: MCPMedia.paths(in: output)
        )
    }

    /// A call that never reached a server. Always a failure — never a success with an excuse.
    static func mcpFailure(_ message: String, startTime: Double) -> ToolExecutionResult {
        ToolExecutionResult(
            success: false,
            output: "",
            error: message,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
    }

    /// When "Sandbox Agent File System" is on, file tools may only touch the active workspace
    /// folder or a folder the user has explicitly authorized. Returns a failure result if the
    /// resolved path falls outside that set, or nil to allow the call to proceed.
    /// An absolute path this command writes to that falls outside the sandbox, if any.
    ///
    /// Deliberately narrow. A shell command's effects cannot be decided statically, so this looks
    /// only for the unambiguous cases — a redirect, or a known-mutating command's absolute target.
    /// It is a guard rail on top of `terminalSafetyLevel`, not a substitute for it: the honest
    /// containment boundary for arbitrary shell is the OS, not a parser.
    public static func shellWriteTargetOutsideSandbox(
        command: String,
        workspace: Workspace,
        settings: AppSettings
    ) -> String? {
        var roots = settings.authorizedFolders.map { canonicalPath($0) }
        roots.append(canonicalPath(workspace.folderPath))
        return shellWriteTargetOutside(command: command, roots: roots)
    }

    /// The same check against an explicit set of writable roots.
    public static func shellWriteTargetOutside(command: String, roots: [String]) -> String? {
        let roots = roots.map { canonicalPath($0) }
        func contained(_ path: String) -> Bool {
            let p = canonicalPath(path)
            return roots.contains { p == $0 || p.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        }

        var candidates: [String] = []

        // Redirects: > /path, >> /path, and tee /path.
        if let regex = try? NSRegularExpression(pattern: #"(?:>>?|\btee\s+(?:-a\s+)?)\s*(~?/[^\s;|&'"]+)"#) {
            let range = NSRange(command.startIndex..<command.endIndex, in: command)
            for m in regex.matches(in: command, range: range) {
                if let r = Range(m.range(at: 1), in: command) { candidates.append(String(command[r])) }
            }
        }

        // Mutating commands given an absolute target.
        let mutating = ["rm", "mv", "cp", "install", "ln", "chmod", "chown", "truncate", "dd", "mkdir", "rmdir", "touch"]
        let head = command.split(whereSeparator: { " \t;|&".contains($0) }).first.map(String.init) ?? ""
        if mutating.contains((head as NSString).lastPathComponent) {
            for token in command.split(whereSeparator: { " \t;|&".contains($0) }).dropFirst() {
                let t = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if t.hasPrefix("/") || t.hasPrefix("~/") { candidates.append(t) }
            }
        }

        // Discarding or redirecting output to the standard devices writes nothing.
        let harmless: Set<String> = ["/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty"]
        return candidates.first { !harmless.contains($0) && !contained($0) }
    }

    /// Resolve a path the way the filesystem will, so a prefix check cannot be walked around.
    ///
    /// `standardizingPath` collapses `..` but **does not follow symlinks**, so a link inside the
    /// workspace pointing at `/etc` passed the containment check. Resolving symlinks closes that;
    /// the last component is resolved separately because a path that does not exist yet (a file
    /// about to be written) resolves to nothing otherwise.
    /// The real location `path` names, as the kernel would reach it: every symlink along the way
    /// is followed, including ones sitting *above* folders that do not exist yet, and `..` is
    /// applied after the link it follows, as the kernel does.
    ///
    /// Resolving only the file's parent let `link/newdir/file` through when `link` pointed outside
    /// the workspace: `newdir` did not exist, so nothing was resolved, the path still looked
    /// inside, and `file_write` created the folders on the far side of the link.
    public static func canonicalPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/")
            ? expanded
            : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded)
        var linksLeft = 40
        let resolved = resolvePath(components: absolute.split(separator: "/").map(String.init), linksLeft: &linksLeft)
        // Foundation reports /private/var, /private/tmp and /private/etc by their /var, /tmp and
        // /etc links; follow suit so paths from both sources compare equal.
        for top in ["var", "tmp", "etc"] where resolved == "/private/\(top)" || resolved.hasPrefix("/private/\(top)/") {
            return String(resolved.dropFirst("/private".count))
        }
        return resolved
    }

    static func resolvePath(components: [String], linksLeft: inout Int) -> String {
        var current = "/"
        for (index, part) in components.enumerated() {
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                // `current` is already real, so its parent is where `..` really goes.
                current = (current as NSString).deletingLastPathComponent
                if current.isEmpty { current = "/" }
                continue
            }
            let candidate = (current as NSString).appendingPathComponent(part)
            if linksLeft > 0, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
                linksLeft -= 1
                let targetPath = target.hasPrefix("/") ? target : (current as NSString).appendingPathComponent(target)
                let rest = components[(index + 1)...]
                return resolvePath(components: targetPath.split(separator: "/").map(String.init) + rest, linksLeft: &linksLeft)
            }
            current = candidate
        }
        return current
    }

    func sandboxDenial(for rawPath: String, workspace: Workspace, settings: AppSettings, startTime: Double) -> ToolExecutionResult? {
        guard settings.sandboxAgentFileSystem else { return nil }

        let cleanPath = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        let standardizedPath = Self.canonicalPath(cleanPath)

        var authorizedRoots = settings.authorizedFolders.map { Self.canonicalPath($0) }
        authorizedRoots.append(Self.canonicalPath(workspace.folderPath))

        let isAuthorized = authorizedRoots.contains { root in
            standardizedPath == root || standardizedPath.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }

        if isAuthorized {
            return nil
        }

        return ToolExecutionResult(
            success: false,
            output: "",
            error: "Blocked by Sandbox Agent File System: '\(cleanPath)' is outside the workspace and authorized folders. Add it under Settings → Advanced → Authorized Workspace Directories, or disable sandboxing.",
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
    }

    /// Whether `command` may run unasked under Terminal Safety Level "Allow Safe Read-Only
    /// Commands". See `SafeShellCommand` for the rules and the bypasses they close.
    public static func isSafeReadOnlyCommand(_ command: String) -> Bool {
        SafeShellCommand.isSafe(command)
    }

    /// Files in `root` the model most likely meant by a path that does not exist, relative to root.
    ///
    /// Telling it to `glob` was not enough: a real run read `ProTerm/Source/SSHSessionManager.swift`
    /// as `ProTermSourceSSHSessionManager.swift` — separators dropped — globbed, found the right
    /// file, and then sent the same mangled path again. Naming the candidate breaks that loop.
    /// Matches are, in order: the same path with separators ignored, then the same file name.
    public static func similarPaths(toMissing path: String, in root: String, limit: Int = 3) -> [String] {
        let rootURL = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).standardizedFileURL
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let missing = URL(fileURLWithPath: path).standardizedFileURL.path
        let missingRelative = missing.hasPrefix(rootPath) ? String(missing.dropFirst(rootPath.count)) : missing
        let missingName = (missing as NSString).lastPathComponent.lowercased()
        let missingFlat = missingRelative.replacingOccurrences(of: "/", with: "").lowercased()
        guard !missingName.isEmpty else { return [] }

        let skipped: Set<String> = [".git", "node_modules", "build", "DerivedData", ".build", "Pods", ".swiftpm"]
        guard let walker = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        var flatMatches: [String] = []
        var nameMatches: [String] = []
        var visited = 0
        for case let url as URL in walker {
            visited += 1
            if visited > 50_000 { break }
            let name = url.lastPathComponent
            if skipped.contains(name) {
                walker.skipDescendants()
                continue
            }
            let relative = String(url.standardizedFileURL.path.dropFirst(rootPath.count))
            let lowerName = name.lowercased()
            if relative.replacingOccurrences(of: "/", with: "").lowercased() == missingFlat {
                flatMatches.append(relative)
            } else if lowerName == missingName
                        || (lowerName.count >= 8 && missingName.hasSuffix(lowerName) && missingName.contains(".")) {
                nameMatches.append(relative)
            }
        }
        return Array((flatMatches + nameMatches.sorted { $0.count < $1.count }).prefix(limit))
    }

    /// Why an edit can't even start: the target is a folder, or isn't there. nil when it's a file.
    /// Same recovery help `file_read` gives — a raw "couldn't be opened" leaves a model retrying
    /// the same mangled path.
    /// The file a read, write or edit tool call is about, for the read-before-edit ledger.
    static func fileReadTracking(
        tool: String, dict: [String: Any], workspace: Workspace
    ) -> (fullPath: String, displayPath: String, isEdit: Bool)? {
        let isEdit = tool == "edit_file" || tool == "multi_edit"
        guard isEdit || tool == "file_read" || tool == "file_write" else { return nil }
        let path = (dict["path"] as? String) ?? (dict["filename"] as? String)
            ?? (dict["filepath"] as? String) ?? (dict["file"] as? String) ?? ""
        guard !path.isEmpty else { return nil }
        let full = path.hasPrefix("/") ? path : (workspace.folderPath as NSString).appendingPathComponent(path)
        return (full, path, isEdit)
    }

    func editTargetProblem(tool: String, path: String, fullPath: String, workspace: Workspace, startTime: Double) -> ToolExecutionResult? {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDirectory)
        if exists, !isDirectory.boolValue { return nil }
        var message: String
        if exists {
            message = "\(tool): '\(path)' is a directory, not a file. Pass the path of one file inside it (`file_list` shows what is there)."
        } else {
            message = "\(tool): '\(path)' does not exist."
            let nearby = Self.similarPaths(toMissing: fullPath, in: workspace.folderPath)
            if nearby.isEmpty {
                message += " Use `glob` to find the right path rather than guessing, or `file_write` to create a new file."
            } else {
                message += " Did you mean: " + nearby.map { "`\($0)`" }.joined(separator: ", ") + "?"
            }
        }
        return ToolExecutionResult(
            success: false, output: "", error: message,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
    }

    /// What `file_read` returns for a directory: its entries, with each subfolder's files inline so
    /// a skills-style layout (`<slug>/SKILL.md`) shows the exact path to read next.
    static func directoryListing(atPath path: String, displayPath: String, limit: Int = 200) -> String {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted()
        var lines: [String] = []
        var example: String?
        for name in names.prefix(limit) {
            let full = (path as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: full, isDirectory: &isDir)
            if isDir.boolValue {
                let children = ((try? fm.contentsOfDirectory(atPath: full)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
                if example == nil, let first = children.first { example = "\(name)/\(first)" }
                let shown = children.prefix(6).joined(separator: ", ")
                lines.append("\(name)/" + (children.isEmpty ? "  (empty)" : "  → \(shown)" + (children.count > 6 ? ", …" : "")))
            } else {
                if example == nil { example = name }
                lines.append(name)
            }
        }
        var output = "\(displayPath) is a directory, not a file — file_read reads files. Its contents:\n"
        output += lines.isEmpty ? "(empty)" : lines.map { "  \($0)" }.joined(separator: "\n")
        if names.count > limit { output += "\n  … and \(names.count - limit) more" }
        output += "\n\nRead one file with its full path, e.g. \((displayPath as NSString).appendingPathComponent(example ?? "<name>"))"
        return output
    }

    /// Lines returned when the caller does not ask for a specific window.
    public static let defaultReadLineLimit = 600
    /// The least a read returns when the file has that many lines left. Models ask for 40- or
    /// 60-line slices and then come back for the next one, and every extra round re-sends the whole
    /// conversation; a few more lines now cost far less than another round.
    public static let minReadWindow = 200
    /// Individual lines longer than this are clipped; minified bundles otherwise blow the budget.
    public static let maxReadLineLength = 2_000

    /// Read a file as numbered lines, windowed by `offset`/`limit`.
    ///
    /// The previous implementation returned the first 10,000 characters and nothing else, with no
    /// way to reach the remainder — on this project's own sources that is 11-18% of the file.
    /// Line numbers matter too: `edit_file` needs an exact `old_string`, and the model picks a
    /// better one when it can see where it is.
    func readFile(
        path: String,
        offset: Int?,
        limit: Int?,
        workspaceRoot: String? = nil,
        startTime: Double
    ) -> ToolExecutionResult {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        let expanded = (cleanPath as NSString).expandingTildeInPath

        // A directory is not a file, and saying "binary or non-UTF8" about one sent a model into
        // retrying the same read until the repeated-failure breaker stopped it. Answer with what it
        // was looking for: the folder's contents, one level into subfolders.
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue {
            return ToolExecutionResult(
                success: true,
                output: Self.directoryListing(atPath: expanded, displayPath: cleanPath),
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }

        let content: String
        do {
            content = try String(contentsOfFile: expanded, encoding: .utf8)
        } catch {
            var message = "Failed to read file '\(cleanPath)': \(error.localizedDescription)"
            if !FileManager.default.fileExists(atPath: expanded) {
                let nearby = workspaceRoot.map { Self.similarPaths(toMissing: expanded, in: $0) } ?? []
                if nearby.isEmpty {
                    message += " The file does not exist — use `glob` to find the right path rather than guessing."
                } else {
                    message += " The file does not exist. Did you mean: "
                        + nearby.map { "`\($0)`" }.joined(separator: ", ") + "?"
                }
            } else {
                message += " If this is a binary or non-UTF8 file, it cannot be read as text."
            }
            return ToolExecutionResult(
                success: false,
                output: "",
                error: message,
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }

        let lines = content.components(separatedBy: "\n")
        let total = lines.count
        let start = max(1, offset ?? 1)
        guard start <= total else {
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "offset \(start) is past the end of '\(cleanPath)' (\(total) lines).",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }
        let count = max(Self.minReadWindow, limit ?? Self.defaultReadLineLimit)
        let end = min(total, start + count - 1)

        let width = String(end).count
        var body: [String] = []
        for number in start...end {
            let raw = lines[number - 1]
            let text = raw.count > Self.maxReadLineLength
                ? String(raw.prefix(Self.maxReadLineLength)) + "… [line clipped]"
                : raw
            body.append("\(String(number).leftPadded(to: width))\t\(text)")
        }

        var header = "\(cleanPath) — \(total) lines"
        if start > 1 || end < total {
            header += ", showing \(start)-\(end)"
        }
        var output = header + "\n" + body.joined(separator: "\n")
        if end < total {
            output += "\n\n[\(total - end) more lines. Continue with offset=\(end + 1).]"
        }

        return ToolExecutionResult(
            success: true,
            output: output,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
    }

    func writeFile(path: String, content: String, startTime: Double) -> ToolExecutionResult {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        let expanded = (cleanPath as NSString).expandingTildeInPath
        let dir = (expanded as NSString).deletingLastPathComponent
        do {
            try fileManager.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try content.write(toFile: expanded, atomically: true, encoding: .utf8)
            return ToolExecutionResult(
                success: true,
                output: "Successfully wrote \(content.count) characters to '\(cleanPath)'",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        } catch {
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "Failed to write file '\(cleanPath)': \(error.localizedDescription)",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }
    }

    /// Names never worth showing an agent. Everything else dotted stays: `.github`, `.env.example`,
    /// `.gitignore` and `.swiftopenwork` are exactly what it needs to find.
    static let listingNoise: Set<String> = [".git", ".DS_Store", ".build", "node_modules", ".swiftpm"]

    func listDirectory(path: String, startTime: Double) -> ToolExecutionResult {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        let expanded = (cleanPath as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: expanded, isDirectory: &isDirectory) else {
            return ToolExecutionResult(
                success: false, output: "",
                error: "Failed to list '\(cleanPath)': it does not exist. Use `glob` to find the right path.",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }
        guard isDirectory.boolValue else {
            return ToolExecutionResult(
                success: false, output: "",
                error: "'\(cleanPath)' is a file, not a directory. Use `file_read` to read it.",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }
        do {
            let items = try fileManager.contentsOfDirectory(atPath: expanded)
                .filter { !Self.listingNoise.contains($0) }
                .sorted()
            let limit = 500
            // A trailing slash marks a folder — without it a model cannot tell one from a file, and
            // tries to read it.
            let lines = items.prefix(limit).map { name -> String in
                var isDir: ObjCBool = false
                fileManager.fileExists(atPath: (expanded as NSString).appendingPathComponent(name), isDirectory: &isDir)
                return isDir.boolValue ? name + "/" : name
            }
            var result = lines.joined(separator: "\n")
            if items.count > limit { result += "\n… and \(items.count - limit) more" }
            return ToolExecutionResult(
                success: true,
                output: result.isEmpty ? "(Directory is empty)" : "Files in \(cleanPath) (folders end in /):\n\(result)",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        } catch {
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "Failed to list directory '\(cleanPath)': \(error.localizedDescription)",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }
    }

    /// Why a delete target must not be removed, or nil when it may be. Public so UI-driven
    /// deletes (the Files panel) can reuse the same refusal the `file_delete` tool applies,
    /// instead of reimplementing it.
    public static func refusedDeleteTarget(_ fullPath: String, workspaceRoot: String) -> String? {
        let target = (fullPath as NSString).standardizingPath
        let root = (workspaceRoot as NSString).standardizingPath
        let home = NSHomeDirectory()
        if target.isEmpty || target == "/" { return "that is the filesystem root." }
        if target == root { return "that is the workspace folder itself." }
        if target == home { return "that is the home folder." }
        if root.hasPrefix(target.hasSuffix("/") ? target : target + "/") { return "that folder contains the workspace." }
        return nil
    }

    /// Why a copy or move can't proceed, or nil when it can. Everything here is checked before the
    /// destination is touched.
    static func transferProblem(tool: String, from: String, to: String, fullFrom: String, fullTo: String) -> String? {
        let fm = FileManager.default
        if from.trimmingCharacters(in: .whitespaces).isEmpty { return "\(tool) requires a `source`. Nothing was changed." }
        if to.trimmingCharacters(in: .whitespaces).isEmpty { return "\(tool) requires a `destination`. Nothing was changed." }
        guard fm.fileExists(atPath: fullFrom) else {
            return "\(tool): source '\(from)' does not exist, so nothing was changed (the destination was left as it was). Use `glob` to find the right path."
        }
        let a = (fullFrom as NSString).standardizingPath
        let b = (fullTo as NSString).standardizingPath
        if a == b { return "\(tool): source and destination are the same path. Nothing was changed." }
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: a, isDirectory: &isDir), isDir.boolValue, b.hasPrefix(a + "/") {
            return "\(tool): cannot put a folder inside itself ('\(to)'). Nothing was changed."
        }
        return nil
    }

    /// Pretty-printed JSON for a `file_write` whose content arrived as an object or array.
    static func prettyJSON(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let string = String(data: data, encoding: .utf8) else { return nil }
        return string + "\n"
    }

    /// Points `process` at the shell, or at `sandbox-exec` wrapping it when Shell Sandbox is on.
    /// The working directory is always writable, since that is where the agent was told to work.
    static func configureLaunch(
        _ process: Process, shellPath: String, command: String, settings: AppSettings, cwd: String
    ) {
        var roots = settings.authorizedFolders.map { canonicalPath($0) }
        roots.append(canonicalPath(cwd))
        if let wrapped = ShellSandbox.wrap(
            shellPath: shellPath, command: command, mode: settings.shellSandboxMode, writableRoots: roots
        ) {
            process.executableURL = URL(fileURLWithPath: wrapped.executable)
            process.arguments = wrapped.arguments
        } else {
            process.executableURL = URL(fileURLWithPath: shellPath)
            process.arguments = ["-c", command]
        }
    }

    /// Wait briefly for the output pipe to close. Synchronous on purpose: a semaphore wait is
    /// not allowed directly in async code, and this one is bounded at 1.5s.
    static func awaitEndOfOutput(_ endOfOutput: DispatchSemaphore) {
        _ = endOfOutput.wait(timeout: .now() + 1.5)
    }

    public struct ProcessRun {
        public var output: String
        public var exitCode: Int32
        public var timedOut: Bool
    }

    /// Run a shell command, draining output as it arrives so a chatty build cannot deadlock on a
    /// full pipe buffer. Used by the build/test tools, which need a longer budget than the
    /// interactive shell tool.
    public func runProcess(
        command: String,
        cwd: String,
        timeoutSeconds: TimeInterval,
        callId: String? = nil
    ) async -> ProcessRun {
        let settings = PersistenceManager.shared.loadSettings()
        let shellPath = settings.terminalShell.isEmpty ? "/bin/zsh" : settings.terminalShell
        let process = Process()
        if let reason = ShellSandbox.unavailableReason(for: settings.shellSandboxMode) {
            return ProcessRun(output: reason, exitCode: -1, timedOut: false)
        }
        Self.configureLaunch(process, shellPath: shellPath, command: command, settings: settings, cwd: cwd)
        process.environment = ToolExecutionEngine.defaultEnvironment(custom: settings.customEnvironmentVariables)
        process.currentDirectoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let state = ShellOutputState(maxBytes: 1_000_000)
        let endOfOutput = DispatchSemaphore(value: 0)
        LiveToolOutput.announce(command: command, callId: callId)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                endOfOutput.signal()
                return
            }
            state.append(chunk)
            // The same bytes the buffer gets, so a build can be watched instead of waited on.
            LiveToolOutput.publish(chunk: String(decoding: chunk, as: UTF8.self), callId: callId)
        }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler {
            if process.isRunning {
                state.markTimedOut()
                // The whole tree, not just the shell: see `ProcessTree.terminate`.
                ProcessTree.terminate(process.processIdentifier)
            }
        }
        timer.resume()

        let exitWaiter = ProcessExitWaiter()
        process.terminationHandler = { _ in exitWaiter.processExited() }
        do {
            try process.run()
        } catch {
            timer.cancel()
            pipe.fileHandleForReading.readabilityHandler = nil
            return ProcessRun(output: "Failed to launch: \(error.localizedDescription)", exitCode: -1, timedOut: false)
        }
        let stopped = await exitWaiter.wait(pid: process.processIdentifier)
        timer.cancel()
        // Wait for the pipe to close, but not forever: a background process the command started
        // (`npm run dev &`) holds it open, and reading to end-of-file would hang the tool call.
        Self.awaitEndOfOutput(endOfOutput)
        pipe.fileHandleForReading.readabilityHandler = nil
        LiveToolOutput.conclude(callId: callId, exitCode: process.terminationStatus)

        let (output, didTimeOut) = state.finalize()
        if stopped {
            return ProcessRun(output: output + "\n\n" + ProcessExitWaiter.stoppedNote, exitCode: -3, timedOut: false)
        }
        return ProcessRun(
            output: didTimeOut
                ? output + "\n\n[timed out after \(Int(timeoutSeconds))s and was terminated]"
                : ShellSandbox.annotate(output: output, mode: settings.shellSandboxMode),
            exitCode: didTimeOut ? -2 : process.terminationStatus,
            timedOut: didTimeOut
        )
    }

    /// Longest an interactive command may run. Longer than the plain shell's two minutes because a
    /// person has to read the prompt and answer it.
    static let interactiveTimeoutSeconds: TimeInterval = 600
    /// How long output must stay quiet before an interactive call returns "still running".
    static let defaultIdleSeconds: TimeInterval = 3

    static func idleSeconds(from value: Any?) -> TimeInterval {
        guard let seconds = intArgument(value) else { return defaultIdleSeconds }
        return TimeInterval(min(60, max(1, seconds)))
    }

    /// Type into the interactive command that is waiting. The text is untrusted input to a program
    /// the user may have started with a shell prompt in it, so it is gated like a command: refused
    /// under the read-only safety level, and held to the same write-outside-the-workspace check.
    func executeSendInput(
        dict: [String: Any], workspace: Workspace, settings: AppSettings, startTime: Double, callId: String? = nil
    ) async -> ToolExecutionResult {
        func fail(_ message: String) -> ToolExecutionResult {
            ToolExecutionResult(success: false, output: "", error: message,
                                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000)
        }
        guard let runner = InteractiveCommandRegistry.runner else {
            return fail("Interactive terminals are not available in this build.")
        }
        switch settings.terminalSafetyLevel {
        case .allowAll, .allowEverything: break
        case .safeOnly:
            return fail("Blocked by Terminal Safety Level (\"Allow Safe Read-Only Commands\"): send_input can type anything into a running program. Switch to \"Always Ask\" or \"Unrestricted\" under Settings → Advanced.")
        case .alwaysAsk:
            if !ApprovedCalls.consume(callId) {
                return fail("Blocked: Terminal Safety Level is \"Always Ask Confirmation\" but no user approval was recorded for this input.")
            }
        }
        let terminate = Self.boolArgument(dict["terminate"]) == true
        let text = dict["text"] as? String ?? ""
        let key = (dict["key"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let pressEnter = Self.boolArgument(dict["press_enter"]) ?? true
        if !terminate, settings.sandboxAgentFileSystem,
           let escape = Self.shellWriteTargetOutsideSandbox(command: text, workspace: workspace, settings: settings) {
            return fail("Blocked by Sandbox Agent File System: this input writes to '\(escape)', which is outside the workspace and authorized folders.")
        }
        guard let input = InteractiveInput.bytes(text: text, pressEnter: pressEnter, key: key) else {
            return fail("Unknown key '\(key ?? "")'. Known keys: \(InteractiveInput.knownKeys).")
        }
        let result = await runner.sendInput(
            input, idleSeconds: Self.idleSeconds(from: dict["idle_seconds"]), terminate: terminate
        )
        let formatted = InteractiveCommandFormatting.format(result, timeoutSeconds: Self.interactiveTimeoutSeconds)
        return ToolExecutionResult(
            success: formatted.success, output: formatted.output, error: formatted.error,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
    }

    /// Run `command` in the terminal the user can type into. Gating (safety level, path checks)
    /// has already happened; the Shell Sandbox still wraps it, since confinement should not depend
    /// on which way the command was launched.
    func executeInteractive(
        command: String,
        cwd: String,
        runner: any InteractiveCommandRunner,
        startTime: Double,
        idleSeconds: TimeInterval
    ) async -> ToolExecutionResult {
        let settings = PersistenceManager.shared.loadSettings()
        if let reason = ShellSandbox.unavailableReason(for: settings.shellSandboxMode) {
            return ToolExecutionResult(success: false, output: "", error: reason,
                                       durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000)
        }
        let shellPath = settings.terminalShell.isEmpty ? "/bin/zsh" : settings.terminalShell
        let process = Process()
        Self.configureLaunch(process, shellPath: shellPath, command: command, settings: settings, cwd: cwd)
        var environment = ToolExecutionEngine.defaultEnvironment(custom: settings.customEnvironmentVariables)
        environment["TERM"] = "xterm-256color"
        AgentSecrets.inject(into: &environment)

        let result = await runner.run(
            executable: process.executableURL?.path ?? shellPath,
            arguments: process.arguments ?? ["-c", command],
            cwd: (cwd as NSString).expandingTildeInPath,
            environment: environment,
            displayCommand: command,
            timeoutSeconds: Self.interactiveTimeoutSeconds,
            idleSeconds: idleSeconds
        )
        let formatted = InteractiveCommandFormatting.format(result, timeoutSeconds: Self.interactiveTimeoutSeconds)
        return ToolExecutionResult(
            success: formatted.success,
            output: formatted.output,
            error: formatted.error,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
    }

    func executeShell(
        command: String,
        cwd: String,
        startTime: Double,
        callId: String? = nil,
        timeoutSeconds: TimeInterval = 120
    ) async -> ToolExecutionResult {
        let settings = PersistenceManager.shared.loadSettings()
        let shellPath = settings.terminalShell.isEmpty ? "/bin/zsh" : settings.terminalShell
        let process = Process()
        if let reason = ShellSandbox.unavailableReason(for: settings.shellSandboxMode) {
            return ToolExecutionResult(success: false, output: "", error: reason, durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000)
        }
        let safeOnly = settings.terminalSafetyLevel == .safeOnly
        let command = safeOnly ? SafeShellCommand.hardenedForSafeLevel(command) : command
        Self.configureLaunch(process, shellPath: shellPath, command: command, settings: settings, cwd: cwd)
        var environment = ToolExecutionEngine.defaultEnvironment(custom: settings.customEnvironmentVariables)
        if safeOnly { environment.merge(SafeShellCommand.gitHardeningEnvironment) { _, new in new } }
        AgentSecrets.inject(into: &environment)
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // Drain the pipe as data arrives instead of reading only after waitUntilExit(): once a
        // command's combined stdout/stderr exceeds the kernel pipe buffer, an unread pipe makes
        // the child block on write() and never exit, which deadlocks waitUntilExit() forever.
        let state = ShellOutputState(maxBytes: 200_000)
        let endOfOutput = DispatchSemaphore(value: 0)
        LiveToolOutput.announce(command: command, callId: callId)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                endOfOutput.signal()
                return
            }
            state.append(chunk)
            LiveToolOutput.publish(chunk: String(decoding: chunk, as: UTF8.self), callId: callId)
        }

        let maxRuntimeSeconds = timeoutSeconds
        let timeoutTimer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timeoutTimer.schedule(deadline: .now() + maxRuntimeSeconds)
        timeoutTimer.setEventHandler {
            if process.isRunning {
                state.markTimedOut()
                // The whole tree, not just the shell: see `ProcessTree.terminate`.
                ProcessTree.terminate(process.processIdentifier)
            }
        }
        timeoutTimer.resume()

        let exitWaiter = ProcessExitWaiter()
        process.terminationHandler = { _ in exitWaiter.processExited() }
        do {
            try process.run()
            let stopped = await exitWaiter.wait(pid: process.processIdentifier)
            timeoutTimer.cancel()
            // Let the handler drain what was written just before exit, but never wait on a pipe a
            // surviving background process still holds open — that used to hang the call forever.
            Self.awaitEndOfOutput(endOfOutput)
            pipe.fileHandleForReading.readabilityHandler = nil
            LiveToolOutput.conclude(callId: callId, exitCode: process.terminationStatus)

            let (output, didTimeOut) = state.finalize()
            if stopped {
                return ToolExecutionResult(
                    success: false,
                    output: output,
                    error: ProcessExitWaiter.stoppedNote,
                    durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                )
            }
            if didTimeOut {
                return ToolExecutionResult(
                    success: false,
                    output: output,
                    error: "Command timed out after \(Int(maxRuntimeSeconds))s and was terminated.",
                    durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                )
            }

            return ToolExecutionResult(
                success: process.terminationStatus == 0,
                output: ShellSandbox.annotate(output: output, mode: settings.shellSandboxMode),
                error: process.terminationStatus != 0 ? "Process exited with code \(process.terminationStatus)" : nil,
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        } catch {
            timeoutTimer.cancel()
            pipe.fileHandleForReading.readabilityHandler = nil
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "Failed to run command: \(error.localizedDescription)",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }
    }

    func evaluateMath(expression: String, startTime: Double) -> ToolExecutionResult {
        do {
            let value = try MathEvaluator.evaluate(expression)
            return ToolExecutionResult(
                success: true,
                output: MathEvaluator.format(value),
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        } catch {
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "Unable to evaluate expression '\(expression)': \(error)",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }
    }

    func executeWebSearch(query: String, startTime: Double) async -> ToolExecutionResult {
        // Stricter than `.urlQueryAllowed`, which leaves `&`, `+` and `#` raw and so turned
        // "C++ & Swift" into a different query.
        var queryAllowed = CharacterSet.alphanumerics
        queryAllowed.insert(charactersIn: "-._~")
        let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? query
        guard let url = URL(string: "https://html.duckduckgo.com/html/?q=\(encodedQuery)") else {
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "Web search for \"\(query)\" failed: could not build a request URL.",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }

        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 6.0

        let html: String
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let decoded = String(data: data, encoding: .utf8) else {
                return ToolExecutionResult(
                    success: false,
                    output: "",
                    error: "Web search for \"\(query)\" failed: the search provider returned an undecodable response.",
                    durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                )
            }
            html = decoded
        } catch {
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "Web search for \"\(query)\" failed: \(error.localizedDescription). Configure a search MCP server (e.g. ddg-search) in Settings → Tools & MCP for more reliable results.",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }

        // Parse search result snippets using regex
        let snippetPattern = "<a class=\"result__snippet[^\"]*\"[^>]*>([\\s\\S]*?)</a>"
        var snippets: [String] = []
        if let regex = try? NSRegularExpression(pattern: snippetPattern, options: []) {
            let nsHtml = html as NSString
            let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: nsHtml.length))
            for m in matches.prefix(5) {
                if m.numberOfRanges > 1 {
                    let rawSnippet = nsHtml.substring(with: m.range(at: 1))
                        .replacingOccurrences(of: "<b>", with: "")
                        .replacingOccurrences(of: "</b>", with: "")
                        .replacingOccurrences(of: "&quot;", with: "\"")
                        .replacingOccurrences(of: "&#x27;", with: "'")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rawSnippet.isEmpty {
                        snippets.append(rawSnippet)
                    }
                }
            }
        }

        guard !snippets.isEmpty else {
            return ToolExecutionResult(
                success: false,
                output: "",
                error: "Web search for \"\(query)\" returned no parseable results. Do not fabricate search findings — tell the user the search failed or configure a search MCP server in Settings → Tools & MCP.",
                durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            )
        }

        var out = "### Live Web Search Results for \"\(query)\":\n\n"
        for (idx, snip) in snippets.enumerated() {
            out += "\(idx + 1). \(snip)\n\n"
        }
        return ToolExecutionResult(
            success: true,
            output: out,
            durationMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        )
    }
}

/// Waits for a launched process without blocking a thread, and stops it when the waiting task is
/// cancelled. `waitUntilExit()` pinned a cooperative thread for the whole run and ignored Stop, so
/// a 10-minute build kept going after the user pressed it.
public final class ProcessExitWaiter: @unchecked Sendable {
    static let stoppedNote = "[stopped: the run was cancelled, so the command and everything it started were terminated]"

    let lock = NSLock()
    var exited = false
    var stopped = false
    var continuation: CheckedContinuation<Void, Never>?

    public init() {}

    /// Call from `Process.terminationHandler`, which must be set before `run()`.
    public func processExited() {
        lock.lock()
        exited = true
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume()
    }

    /// Marks the run stopped, unless the process already exited on its own.
    func stopIfRunning() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if !exited { stopped = true }
        return stopped
    }

    /// Returns once the process has exited. If the task is cancelled first, the process tree is
    /// terminated and this still waits for the exit, then returns true.
    public func wait(pid: Int32) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
                park(waiting)
            }
        } onCancel: {
            if self.stopIfRunning() { ProcessTree.terminate(pid) }
        }
        return wasStopped()
    }

    func park(_ waiting: CheckedContinuation<Void, Never>) {
        lock.lock()
        if exited {
            lock.unlock()
            waiting.resume()
        } else {
            continuation = waiting
            lock.unlock()
        }
    }

    func wasStopped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }
}

/// Thread-safe accumulator for a running `Process`'s piped output, capping memory use on runaway
/// commands and recording whether the process was killed for exceeding its time budget. Shared by
/// ToolExecutionEngine's terminal_command and MCPProtocol's executeAppleScript, both of which drain
/// output incrementally to avoid the classic Process/Pipe deadlock (reading only after
/// waitUntilExit() blocks forever once output exceeds the pipe buffer).
public final class ShellOutputState: @unchecked Sendable {
    let lock = NSLock()
    var data = Data()
    /// The newest bytes once `data` (the start of the output) is full: errors and summaries come last.
    private var tail = Data()
    var timedOut = false
    var wasTruncated = false
    let maxBytes: Int

    public init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    public func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        let headLimit = maxBytes * 3 / 10
        let tailLimit = maxBytes - headLimit
        let room = max(0, headLimit - data.count)
        data.append(chunk.prefix(room))
        tail.append(chunk.dropFirst(room))
        if tail.count > tailLimit {
            wasTruncated = true
            // Trimmed in batches, so a chatty command does not copy the buffer on every read.
            if tail.count > tailLimit * 2 { tail = Data(tail.suffix(tailLimit)) }
        }
    }

    public func markTimedOut() {
        lock.lock()
        timedOut = true
        lock.unlock()
    }

    public func finalize() -> (output: String, didTimeOut: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let kept = tail.suffix(maxBytes - maxBytes * 3 / 10)
        // Lossy decoding: a cut through a multi-byte character, or one stray byte, must not
        // turn the whole output into nothing.
        let text: String
        if wasTruncated {
            text = String(decoding: data, as: UTF8.self)
                + "\n...[output truncated: the middle is left out]...\n"
                + String(decoding: kept, as: UTF8.self)
        } else {
            text = String(decoding: data + kept, as: UTF8.self)
        }
        return (text, timedOut)
    }
}

extension String {
    /// Right-align a line number so numbered output stays in a column.
    public func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}
