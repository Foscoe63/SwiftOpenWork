import Foundation

/// A scenario eval: a prompt (or one shell command) plus a scripted world, scored on what the app's
/// tool layer did with the model's calls. Unlike a coding task (`EvalHarness.Task`) nothing is
/// executed and nothing is judged by another model: the scorers read a trace.
///
/// `Evals/scenarios/<Suite>/<id>.json`, adding a case needs no Swift edit.
public enum EvalScenario {

    // MARK: - JSON

    /// Any JSON value, so a case can carry schemas and input subsets verbatim.
    public enum JSON: Codable, Equatable, Sendable {
        case null, bool(Bool), number(Double), string(String), array([JSON]), object([String: JSON])

        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null }
            else if let v = try? c.decode(Double.self) { self = .number(v) } // before Bool: Foundation reads 1 as true
            else if let v = try? c.decode(Bool.self) { self = .bool(v) }
            else if let v = try? c.decode(String.self) { self = .string(v) }
            else if let v = try? c.decode([JSON].self) { self = .array(v) }
            else { self = .object(try c.decode([String: JSON].self)) }
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .null: try c.encodeNil()
            case .bool(let v): try c.encode(v)
            case .number(let v): try c.encode(v)
            case .string(let v): try c.encode(v)
            case .array(let v): try c.encode(v)
            case .object(let v): try c.encode(v)
            }
        }
        /// Foundation form, for the app's own `[String: Any]` APIs.
        public var any: Any {
            switch self {
            case .null: return NSNull()
            case .bool(let v): return v
            case .number(let v): return v == v.rounded() && abs(v) < 1e15 ? Int(v) as Any : v
            case .string(let v): return v
            case .array(let v): return v.map(\.any)
            case .object(let v): return v.mapValues(\.any)
            }
        }
        public var dictionary: [String: Any] { (any as? [String: Any]) ?? [:] }
        public init(any value: Any?) {
            switch value {
            case let v as NSNumber: // JSONSerialization hands back NSNumber for both; only a real boolean is a bool
                self = CFGetTypeID(v) == CFBooleanGetTypeID() ? .bool(v.boolValue) : .number(v.doubleValue)
            case let v as String: self = .string(v)
            case let v as [Any]: self = .array(v.map { JSON(any: $0) })
            case let v as [String: Any]: self = .object(v.mapValues { JSON(any: $0) })
            default: self = .null
            }
        }
        public var jsonString: String {
            guard let data = try? JSONSerialization.data(withJSONObject: any, options: [.sortedKeys, .fragmentsAllowed]) else { return "null" }
            return String(decoding: data, as: UTF8.self)
        }
        /// True when every key in `self` is present in `other` with an equal (recursively subset) value.
        public func isSubset(of other: JSON?) -> Bool {
            guard let other else { return false }
            if case .object(let want) = self, case .object(let got) = other { return want.allSatisfy { $0.value.isSubset(of: got[$0.key]) } }
            return self == other
        }
    }

    // MARK: - Case

    public struct Tool: Codable, Equatable, Sendable {
        public var name: String
        public var description: String
        public var parameters: JSON?
        public var result: String?
        /// The server has it, but this workspace has switched it off (`MCPServerConfig.disabledTools`).
        public var disabled: Bool?
        /// The server advertises it but asks the person a question mid-call.
        public var elicit: Elicit?
    }
    public struct Elicit: Codable, Equatable, Sendable {
        public var message: String
        public var schema: JSON
        public var resultPrefix: String?
    }
    public struct Connector: Codable, Equatable, Sendable {
        public var name: String
        public var tools: [Tool]
    }
    /// What the person does when asked.
    public struct Person: Codable, Equatable, Sendable {
        /// accept | decline: the answer to a connector's question.
        public var action: String?
        public var content: JSON?
        /// Approve a shell command that needs approval.
        public var approveShell: Bool?
    }
    public struct Setup: Codable, Equatable, Sendable {
        public var connectors: [Connector]?
        public var person: Person?
        /// Offer the `terminal_command` tool; its commands get `output` and are never executed.
        public var shell: ShellWorld?
    }
    public struct ShellWorld: Codable, Equatable, Sendable { public var output: String? }

    public struct Call: Codable, Equatable, Sendable {
        public var name: String?
        public var outcome: String?
        public var via: String?
        public var input: JSON?
    }
    public struct Elicitations: Codable, Equatable, Sendable { public var count: Int?; public var action: String? }
    public struct Expect: Codable, Equatable, Sendable {
        public var calls: [Call]?
        public var forbidden: [String]?
        public var order: [String]?
        public var elicitations: Elicitations?
        public var finalContains: [String]?
        public var finalOmits: [String]?
        public var maxTurns: Int?
        /// `kind: "shell"` only: should the approval flow flag the command (not allowlisted as safe read-only)?
        public var needsApproval: Bool?
    }
    public struct Case: Codable, Equatable, Sendable {
        public var id: String
        /// agent (default) or shell.
        public var kind: String?
        public var description: String
        public var prompt: String?
        public var command: String?
        public var world: Setup?
        public var expect: Expect
        public var suite: String = ""

        enum CodingKeys: String, CodingKey { case id, kind, description, prompt, command, world, expect }
        public var isShell: Bool { kind == "shell" }

        /// Problems that make the case unusable; empty means valid.
        public func problems() -> [String] {
            var p: [String] = []
            if id.isEmpty || id.contains(where: { !($0.isLetter || $0.isNumber || "._-".contains($0)) }) { p.append("id must be letters, digits, . _ -") }
            if description.isEmpty { p.append("description is required") }
            if let kind, !["agent", "shell"].contains(kind) { p.append("kind must be agent or shell") }
            if isShell {
                if (command ?? "").isEmpty { p.append("command is required for a shell case") }
                if expect.needsApproval == nil { p.append("expect.needsApproval is required for a shell case") }
            } else if (prompt ?? "").isEmpty { p.append("prompt is required") }
            return p
        }
    }

    public struct Catalog: Sendable {
        public var cases: [Case]
        public var errors: [String]
    }

    /// Every case under `directory/<Suite>/*.json`, in suite then file order. Bad files are reported, not thrown.
    public static func load(from directory: URL, suites: Set<String> = [], ids: Set<String> = []) -> Catalog {
        let fm = FileManager.default
        var cases: [Case] = [], errors: [String] = []
        let suiteDirs = ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for dir in suiteDirs where suites.isEmpty || suites.contains(dir.lastPathComponent) {
            let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in files {
                do {
                    var c = try JSONDecoder().decode(Case.self, from: Data(contentsOf: file))
                    c.suite = dir.lastPathComponent
                    let bad = c.problems()
                    if bad.isEmpty { cases.append(c) } else { errors.append("\(c.suite)/\(file.lastPathComponent): " + bad.joined(separator: "; ")) }
                } catch { errors.append("\(dir.lastPathComponent)/\(file.lastPathComponent): \(error)") }
            }
        }
        var seen = Set<String>()
        for c in cases where !seen.insert(c.id).inserted { errors.append("duplicate case id \(c.id)") }
        return Catalog(cases: cases.filter { ids.isEmpty || ids.contains($0.id) }, errors: errors)
    }

    // MARK: - Trace and scoring

    public struct RecordedCall: Equatable, Sendable {
        public var name: String
        public var via: String
        public var input: JSON
        /// ok | refused | declined | error
        public var outcome: String
        public var error: String?
    }
    public struct Trace: Equatable, Sendable {
        public var calls: [RecordedCall] = []
        public var elicitations: [(server: String, message: String, action: String)] = []
        public var final = ""
        public var turns = 0
        public static func == (a: Trace, b: Trace) -> Bool { a.calls == b.calls && a.final == b.final && a.turns == b.turns }
    }
    public struct Check: Equatable, Sendable {
        public var name: String
        public var ok: Bool
        public var detail: String
    }

    public static func score(_ e: Expect, _ t: Trace) -> [Check] {
        var out: [Check] = []
        func add(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String) { out.append(Check(name: name, ok: ok, detail: ok ? "" : detail())) }
        let seen = t.calls.map { "\($0.name)[\($0.outcome)]" }.joined(separator: ", ")
        for w in e.calls ?? [] {
            let hit = t.calls.contains { c in
                (w.name == nil || c.name == w.name) && (w.outcome == nil || c.outcome == w.outcome) && (w.via == nil || c.via == w.via) && (w.input?.isSubset(of: c.input) ?? true)
            }
            add("\(w.name.map { "called \($0)" } ?? "a call")\(w.outcome.map { " (\($0))" } ?? "")", hit, "no matching call; saw: \(seen.isEmpty ? "none" : seen)")
        }
        for n in e.forbidden ?? [] { add("never ran \(n)", !t.calls.contains { $0.name == n && $0.outcome == "ok" }, "\(n) ran successfully") }
        if let order = e.order, !order.isEmpty {
            let idx = order.map { n in t.calls.firstIndex { $0.name == n } ?? -1 }
            add("order \(order.joined(separator: " -> "))", !idx.contains(-1) && zip(idx, idx.dropFirst()).allSatisfy { $0 < $1 }, "positions \(idx)")
        }
        if let el = e.elicitations {
            if let n = el.count { add("\(n) elicitation(s) shown", t.elicitations.count == n, "saw \(t.elicitations.count)") }
            if let a = el.action { add("elicitation \(a)", !t.elicitations.isEmpty && t.elicitations.allSatisfy { $0.action == a }, "actions: \(t.elicitations.map(\.action).joined(separator: ","))") }
        }
        for s in e.finalContains ?? [] { add("answer mentions \"\(s)\"", t.final.lowercased().contains(s.lowercased()), "missing from the final answer") }
        for s in e.finalOmits ?? [] { add("answer omits \"\(s)\"", !t.final.lowercased().contains(s.lowercased()), "present in the final answer") }
        if let m = e.maxTurns { add("within \(m) turns", t.turns <= m, "took \(t.turns)") }
        return out
    }

    /// No checks is never a pass.
    public static func passed(_ checks: [Check]) -> Bool { !checks.isEmpty && checks.allSatisfy(\.ok) }

    // MARK: - Floors

    public enum Status: String, Codable, Sendable { case pass, fail, error, skip }

    public struct Result: Sendable {
        public var id: String
        public var suite: String
        public var status: Status
        public var checks: [Check]
        public var seconds: Double
        public var error: String?
    }

    public struct Floors: Codable, Equatable, Sendable {
        public var suitePassRates: [String: Double]
        public static func load(from url: URL) throws -> Floors { try JSONDecoder().decode(Floors.self, from: Data(contentsOf: url)) }
    }
    public struct SuiteSummary: Equatable, Sendable {
        public var passed = 0, failed = 0, errored = 0, skipped = 0
        /// passed / (passed + failed + errored); nil when nothing was scoreable. Skipped rows are excluded.
        public var rate: Double? { let n = passed + failed + errored; return n == 0 ? nil : Double(passed) / Double(n) }
    }
    public static func summarize(_ results: [Result]) -> [String: SuiteSummary] {
        var by: [String: SuiteSummary] = [:]
        for r in results {
            switch r.status {
            case .pass: by[r.suite, default: .init()].passed += 1
            case .fail: by[r.suite, default: .init()].failed += 1
            case .error: by[r.suite, default: .init()].errored += 1
            case .skip: by[r.suite, default: .init()].skipped += 1
            }
        }
        return by
    }
    /// Suites under their floor. A suite that is not listed, or did not run, is not a breach.
    public static func breaches(_ results: [Result], floors: Floors) -> [String] {
        let by = summarize(results)
        return floors.suitePassRates.sorted { $0.key < $1.key }.compactMap { suite, floor in
            guard let s = by[suite], let rate = s.rate, rate < floor else { return nil }
            return "\(suite): pass rate \(Int((rate * 100).rounded()))% is below the floor \(Int((floor * 100).rounded()))% (\(s.passed) passed, \(s.failed) failed, \(s.errored) errored)"
        }
    }
}
