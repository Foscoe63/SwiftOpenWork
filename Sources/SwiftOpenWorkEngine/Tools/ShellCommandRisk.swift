import Foundation

/// Reads a shell command the way the approval card needs it: what kind of action it is ("Run a
/// Python script", "Install Node packages") and which risk signals it carries. Pure and synchronous.
///
/// A reading aid for the person deciding, not a policy gate: nothing is allowed or refused from it.
/// It is escalate-biased: a command it cannot fully read (command substitution, `eval`, a pipe
/// into a shell) reports `.uncheckable` as a signal of its own, so an approval never calls an
/// unreadable command clean.
public enum ShellCommandRisk {

    public enum Signal: String, CaseIterable, Sendable {
        case deletesFiles, usesAdminRights, downloads, changesMac, runsInBackground, uncheckable
    }

    public enum Action: String, Sendable {
        case installPythonPackages = "Install Python packages"
        case installNodePackages = "Install Node packages"
        case installSystemPackages = "Install system packages"
        case runPythonScript = "Run a Python script"
        case runPythonCode = "Run Python code"
        case runNodeScript = "Run a Node script"
        case shellCommand = "Run a shell command"
    }

    public struct Finding: Equatable, Sendable {
        public let signal: Signal
        public let title: String
        public let detail: String
    }

    public struct Report: Equatable, Sendable {
        public let action: Action
        public let findings: [Finding]
        /// The checks that came back clean ("No file deletion or admin rights"). Nil when nothing
        /// came back clean or the command could not be fully read.
        public let cleanSummary: String?
        public var signals: Set<Signal> { Set(findings.map(\.signal)) }
    }

    struct Simple: Equatable {
        let program: String
        let args: [String]
        let isPipeTarget: Bool
    }

    // MARK: - Scan

    public static func scan(_ command: String, background: Bool = false) -> Report {
        let parsed = parse(command)
        let commands = parsed.commands.flatMap(unwrap)
        var findings: [Finding] = []
        func add(_ s: Signal, _ title: String, _ detail: String) { findings.append(Finding(signal: s, title: title, detail: detail)) }

        if commands.contains(where: deletes) {
            add(.deletesFiles, "Deletes files", "Removes files or folders. Deleted files don't go to the Trash.")
        }
        if commands.contains(where: { admin.contains($0.program) }) {
            add(.usesAdminRights, "Uses admin rights", "Asks to run part of the command as an administrator (root).")
        }
        let sources = downloadSources(commands)
        if !sources.isEmpty {
            add(.downloads, "Downloads code from the internet", sources.prefix(2).map(\.detail).joined(separator: " "))
        }
        if commands.contains(where: changesMacSettings) {
            add(.changesMac, "Changes this Mac", "Changes the Mac's settings, services, permissions, or running processes.")
        }
        if background || parsed.backgrounded {
            add(.runsInBackground, "Keeps running in the background",
                "Starts a process that keeps running after this step until it is stopped.")
        }
        let uncheckable = parsed.opaque || commands.contains(where: opaqueCode)
        if uncheckable {
            add(.uncheckable, "Couldn't fully check this command",
                "Part of it is built while it runs, so the app can't see everything it will do. Read the full command before you approve.")
        }
        let found = Set(findings.map(\.signal))
        var clean: [String] = []
        if !found.contains(.deletesFiles) { clean.append("file deletion") }
        if !found.contains(.usesAdminRights) { clean.append("admin rights") }
        if !found.contains(.downloads) { clean.append("downloads") }
        let summary: String? = (uncheckable || clean.isEmpty) ? nil
            : "No " + (clean.count > 1 ? clean.dropLast().joined(separator: ", ") + " or " + clean.last! : clean[0])
        return Report(action: action(for: commands), findings: findings, cleanSummary: summary)
    }

    // MARK: - Tables

    private static let admin: Set<String> = ["sudo", "su", "doas", "pkexec"]
    private static let deleting: Set<String> = ["rm", "rmdir", "unlink", "shred", "srm", "truncate"]
    private static let setup: Set<String> = ["cd", "export", "set", "source", ".", "mkdir", "echo", "true", "pushd", "popd", "ls", "pwd"]
    private static let wrappers: Set<String> = ["sudo", "doas", "env", "nohup", "time", "nice", "timeout", "xargs", "exec", "command", "stdbuf"]
    private static let keywords: Set<String> = ["do", "then", "else", "elif", "if", "while", "until", "!", "{", "}", "done", "fi", "esac"]
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ash", "ksh", "fish"]
    private static let macChangers: Set<String> = [
        "defaults", "launchctl", "systemsetup", "scutil", "networksetup", "csrutil", "spctl", "pmset", "dscl",
        "diskutil", "chflags", "kextload", "tmutil", "killall", "pkill", "kill", "shutdown", "reboot", "osascript",
        "crontab", "chown", "chmod", "mount", "umount",
    ]

    private enum Source {
        case pypi, npm, system, registry, git, web
        var detail: String {
            switch self {
            case .pypi: "Installs packages from PyPI."
            case .npm: "Installs packages from the npm registry."
            case .system: "Installs system packages."
            case .registry: "Installs packages from a public registry."
            case .git: "Copies code from a git repository."
            case .web: "Fetches files from the internet. Check the address is one you trust."
            }
        }
    }

    private static func isPython(_ p: String) -> Bool { p == "python" || p == "python2" || p.hasPrefix("python3") }

    private static func deletes(_ c: Simple) -> Bool {
        if deleting.contains(c.program) { return true }
        switch c.program {
        case "find":
            if c.args.contains("-delete") { return true }
            return c.args.enumerated().contains { i, a in
                (a == "-exec" || a == "-execdir") && c.args.indices.contains(i + 1) && deleting.contains(basename(c.args[i + 1]))
            }
        case "git": return ["clean", "rm"].contains(sub(c))
        default: return false
        }
    }

    private static func changesMacSettings(_ c: Simple) -> Bool {
        macChangers.contains(c.program) || (c.program == "brew" && ["services", "tap", "link", "unlink", "cask"].contains(sub(c) ?? ""))
    }

    private static func opaqueCode(_ c: Simple) -> Bool {
        c.program == "eval" || (c.isPipeTarget && (shells.contains(c.program) || isPython(c.program)))
    }

    private static func downloadSources(_ commands: [Simple]) -> [Source] {
        var out: [Source] = []
        func add(_ s: Source) { if !out.contains(s) { out.append(s) } }
        for c in commands {
            let s = sub(c)
            switch c.program {
            case "pip", "pip3", "pipx": if s == "install" || s == "download" { add(.pypi) }
            case "uv": if (s == "pip" && c.args.contains("install")) || ["add", "sync", "tool"].contains(s ?? "") { add(.pypi) }
            case "uvx": add(.pypi)
            case "npm", "pnpm", "yarn", "bun": if ["install", "i", "add", "ci"].contains(s ?? "") || (c.program == "yarn" && s == nil) { add(.npm) }
            case "npx", "bunx", "pnpx": add(.npm)
            case "apk", "apt", "apt-get", "brew", "dnf", "yum": if s == "add" || s == "install" { add(.system) }
            case "gem", "cargo", "go": if ["install", "add", "get"].contains(s ?? "") { add(.registry) }
            case "git": if ["clone", "pull", "fetch"].contains(s ?? "") { add(.git) }
            case "curl", "wget": add(.web)
            default:
                if isPython(c.program), c.args.first == "-m", c.args.dropFirst().first == "pip", c.args.contains("install") { add(.pypi) }
            }
        }
        return out
    }

    /// Installs win over running, since they are what the person most needs to recognise.
    private static func action(for commands: [Simple]) -> Action {
        let src = downloadSources(commands)
        if src.contains(.pypi) { return .installPythonPackages }
        if src.contains(.npm) { return .installNodePackages }
        if src.contains(.system) { return .installSystemPackages }
        guard let main = commands.first(where: { !setup.contains($0.program) }) else { return .shellCommand }
        if isPython(main.program) {
            if main.args.first == "-c" { return .runPythonCode }
            if let a = main.args.first, a == "-m" || !a.hasPrefix("-") { return .runPythonScript }
        }
        if main.program == "node", let a = main.args.first, !a.hasPrefix("-") { return .runNodeScript }
        return .shellCommand
    }

    // MARK: - Parsing

    struct Parsed {
        let commands: [Simple]
        let opaque: Bool
        let backgrounded: Bool
    }

    /// Splits on `;`, `&&`, `||`, `|`, `&`, newlines and parentheses, honouring quotes and backslashes.
    static func parse(_ command: String) -> Parsed {
        var commands: [Simple] = []
        var words: [String] = []
        var word = ""
        var hasWord = false
        var opaque = false
        var background = false
        var nextPipe = false
        var quote: Character?
        var chars = Array(command)
        chars.append("\n")
        var i = 0

        func endWord() { if hasWord { words.append(word) }; word = ""; hasWord = false }
        func endCommand(pipe: Bool) {
            endWord()
            if let s = simple(words, pipe: nextPipe) { commands.append(s) }
            words = []
            nextPipe = pipe
        }
        while i < chars.count {
            let c = chars[i]
            let n: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if let open = quote {
                if c == open { quote = nil }
                else if open == "\"", c == "\\", let n { word.append(n); i += 1 }
                else {
                    if open == "\"", c == "`" || (c == "$" && n == "(") { opaque = true }
                    word.append(c)
                }
                i += 1
                continue
            }
            switch c {
            case "'", "\"": quote = c; hasWord = true
            case "\\": if let n, n != "\n" { word.append(n); hasWord = true }; i += 1
            case "`": opaque = true; endCommand(pipe: false)
            case "$" where n == "(": opaque = true; endCommand(pipe: false); i += 1
            case " ", "\t": endWord()
            case "\n", ";", "(", ")": endCommand(pipe: false)
            case "&":
                if n == "&" { i += 1; endCommand(pipe: false) }
                else if n != ">" {
                    if !words.isEmpty || hasWord { background = true }
                    endCommand(pipe: false)
                }
            case "|":
                if n == "|" { i += 1; endCommand(pipe: false) } else { endCommand(pipe: true) }
            case ">", "<":
                if n == "(" { opaque = true; endCommand(pipe: false); i += 2; continue }
                if hasWord, !word.isEmpty, word.allSatisfy(\.isNumber) { word = ""; hasWord = false }
                endWord()
                if n == ">" || n == "&" { i += 1 }
                i += 1
                while i < chars.count, chars[i] == " " { i += 1 }
                while i < chars.count, !" \t\n;|&()".contains(chars[i]) { i += 1 }
                continue
            default: word.append(c); hasWord = true
            }
            i += 1
        }
        if quote != nil { opaque = true }
        return Parsed(commands: commands, opaque: opaque, backgrounded: background)
    }

    private static func simple(_ words: [String], pipe: Bool) -> Simple? {
        var rest = words[...]
        while let f = rest.first, keywords.contains(f) || isAssignment(f) || f == "for" || f == "case" {
            if f == "for" || f == "case" { return nil }
            rest = rest.dropFirst()
        }
        guard let p = rest.first else { return nil }
        return Simple(program: basename(p), args: Array(rest.dropFirst()), isPipeTarget: pipe)
    }

    /// The command plus, for wrappers (`sudo`, `env`, `xargs`, …), the command they run.
    private static func unwrap(_ c: Simple) -> [Simple] {
        guard wrappers.contains(c.program) else { return [c] }
        var rest = c.args[...]
        while let f = rest.first, f.hasPrefix("-") || isAssignment(f) || Double(f) != nil { rest = rest.dropFirst() }
        guard let inner = rest.first else { return [c] }
        return [c] + unwrap(Simple(program: basename(inner), args: Array(rest.dropFirst()), isPipeTarget: c.isPipeTarget))
    }

    private static func sub(_ c: Simple) -> String? { c.args.first { !$0.hasPrefix("-") }?.lowercased() }
    private static func isAssignment(_ w: String) -> Bool {
        guard let eq = w.firstIndex(of: "="), eq != w.startIndex else { return false }
        return w[..<eq].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
    private static func basename(_ p: String) -> String { (p.split(separator: "/").last.map(String.init) ?? p).lowercased() }
}
