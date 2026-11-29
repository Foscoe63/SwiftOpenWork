import Foundation
import SwiftOpenWorkCore

/// Deferred built-in tools. Every enabled tool's full schema rides along with every request, and
/// the specialised ones (worktrees, live preview, screenshots, image generation, PR helpers) are
/// needed in a small share of turns. They are listed by name and one line instead, and the model
/// loads the ones it needs with `tool_describe` — the same shape `MCPToolSearch` gives MCP tools.
/// The everyday set (files, search, shell, git, edits) always stays loaded.
public enum BuiltInToolSearch {

    /// Names that may be deferred. Anything not listed is always sent.
    public static let deferrable: Set<String> = [
        "worktree_create", "worktree_list", "worktree_remove", "worktree_merge",
        "screenshot_window", "accessibility_tree", "run_app", "quit_app",
        "preview_start", "preview_check", "preview_logs", "preview_stop",
        "generate_image", "mlx_vision_describe", "gmail_list", "google_calendar_list",
        "mac_reminders_list", "mac_reminders_add", "mac_reminders_complete", "mac_calendar_list", "mac_calendar_add", "mac_contacts_search", "mac_notes_search", "mac_notes_read", "mac_notes_create", "mac_music", "mac_mail_unread",
        "pr_status", "pr_create", "setup_xcode_language_server", "call_hierarchy",
        "document_symbols", "symbol_info", "document_extract", "revert_changes",
    ]

    /// More that a small local model can do without up front. Every schema costs context the model
    /// would rather spend on the task, and a short list is also easier to choose from. Still
    /// loadable with `tool_describe`, and kept loaded when the prompt names what they do.
    public static let compactExtra: Set<String> = [
        "rename_symbol", "find_references", "go_to_definition", "code_diagnostics",
        "file_copy", "file_move", "document_create", "calculator", "get_current_date",
        "memory_store", "memory_recall", "mcp_resources",
    ]

    /// Everything `tool_describe` may load.
    public static var loadable: Set<String> { deferrable.union(compactExtra) }

    /// A local model with a window this size or smaller gets the compact profile. Above it the
    /// schemas are a small share of the window and the extra lookup step is not worth taking.
    public static let compactContextCeiling = 65_536

    /// `SWIFTOPENWORK_COMPACT_TOOLS=on|off` forces the profile for an eval run, which registers its
    /// model as a cloud provider and so would never get it otherwise. Unset means automatic.
    public static func usesCompactProfile(
        providerType: ProviderType, contextWindow: Int,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        switch environment["SWIFTOPENWORK_COMPACT_TOOLS"]?.lowercased() {
        case "on", "1", "true": return true
        case "off", "0", "false": return false
        default: return providerType == .local && contextWindow <= compactContextCeiling
        }
    }

    /// Below this many deferrable tools the listing costs about what the schemas do.
    public static let minimumToWarrantDeferral = 4

    /// Words too common to say a prompt is about one tool.
    private static let generic: Set<String> = [
        "create", "list", "remove", "merge", "check", "start", "stop", "logs", "status", "describe",
        "symbol", "symbols", "document", "window",
    ]

    /// Extra generic words for the compact profile, whose names include very common ones.
    private static let compactGeneric: Set<String> = [
        "find", "file", "copy", "move", "code", "memory", "store", "recall", "date", "references",
        "resources", "definition", "diagnostics",
    ]

    /// Deferrable tools that have been sent in full in a chat, so they stay sent.
    ///
    /// Which tools a request carries is the first thing the prompt cache reads. Loading a tool only
    /// when the latest message happens to name it made the set change from one message to the next,
    /// and every change re-sent the whole conversation uncached. Once a tool is loaded in a chat it
    /// stays loaded, so the set only grows. In memory only; a restart starts over.
    public final class LoadedInChat: @unchecked Sendable {
        public static let shared = LoadedInChat()
        private let lock = NSLock()
        private var byChat: [String: Set<String>] = [:]
        static let limit = 100

        public func names(for chatId: String) -> Set<String> {
            lock.lock(); defer { lock.unlock() }
            return byChat[chatId] ?? []
        }

        public func record(_ names: some Sequence<String>, for chatId: String) {
            lock.lock(); defer { lock.unlock() }
            let added = byChat[chatId, default: []].union(names)
            if byChat[chatId] == nil, byChat.count >= Self.limit, let drop = byChat.keys.first { byChat[drop] = nil }
            byChat[chatId] = added
        }
    }

    /// Splits `tools` into those sent in full and those deferred. A tool stays loaded when the
    /// prompt names what it does ("worktree", "screenshot", "preview"), so a request that plainly
    /// needs one does not spend a round trip finding it.
    public static func partition(
        _ tools: [Tool], prompt: String, alreadyLoaded: Set<String> = [], compact: Bool = false
    ) -> (loaded: [Tool], deferred: [Tool]) {
        let pool = compact ? loadable : deferrable
        let candidates = tools.filter { pool.contains($0.name) && !alreadyLoaded.contains($0.name) }
        guard candidates.count >= minimumToWarrantDeferral else { return (tools, []) }
        let lowered = prompt.lowercased()
        let deferredNames = Set(candidates.filter { !promptMentions($0, in: lowered, compact: compact) }.map(\.name))
        guard deferredNames.count >= minimumToWarrantDeferral else { return (tools, []) }
        return (tools.filter { !deferredNames.contains($0.name) }, tools.filter { deferredNames.contains($0.name) })
    }

    static func promptMentions(_ tool: Tool, in loweredPrompt: String, compact: Bool = false) -> Bool {
        tool.name.split(separator: "_").map(String.init)
            .filter { $0.count >= 4 && !generic.contains($0) && !(compact && compactGeneric.contains($0)) }
            .contains { loweredPrompt.contains($0) }
    }

    /// One line per deferred tool, for the system prompt.
    public static func listing(_ deferred: [Tool]) -> String {
        deferred.sorted { $0.name < $1.name }.map { tool in
            let summary = MCPToolSearch.oneLine(tool.description)
            return "- `\(tool.name)`" + (summary.isEmpty ? "" : ": \(summary)")
        }.joined(separator: "\n")
    }

    public static func promptSection(_ deferred: [Tool]) -> String {
        guard !deferred.isEmpty else { return "" }
        return """

        ### More tools (\(deferred.count)) — schemas not loaded
        \(listing(deferred))
        Call `tool_describe` with a tool name or a few keywords to load what you need; the tools it returns are then callable directly. Do not guess parameters for a tool you have not described.
        """
    }
}
