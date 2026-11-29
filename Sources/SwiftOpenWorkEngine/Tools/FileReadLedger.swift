import Foundation

/// Which files an agent session has looked at, and what they looked like.
///
/// A weak model will happily `edit_file` from memory of a file it never opened, or of an older
/// version of it. The edit then either misses, or worse, lands on text that changed underneath it.
/// The rule is simple: a session may edit a file only after it has read (or written) it, and only
/// while the file is still as it was then. Whitespace-tolerant matching softens a miss; it does
/// not stop an edit against stale content.
final class FileReadLedger: @unchecked Sendable {
    static let shared = FileReadLedger()

    struct Fingerprint: Equatable {
        var size: UInt64
        var modified: TimeInterval
    }

    enum Problem: Equatable {
        case neverRead
        case changedSinceRead
    }

    private let lock = NSLock()
    private var seen: [String: [String: Fingerprint]] = [:]

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func fingerprint(of path: String) -> Fingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else { return nil }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return Fingerprint(size: size, modified: modified)
    }

    /// Record the file as it is now. Call after a read, a write or an edit by this session.
    func note(sessionId: String, path: String) {
        let key = Self.canonical(path)
        guard let fingerprint = Self.fingerprint(of: key) else { return }
        lock.lock()
        defer { lock.unlock() }
        seen[sessionId, default: [:]][key] = fingerprint
    }

    /// Why an edit to `path` should be refused, or nil when it may go ahead.
    func problem(sessionId: String, path: String) -> Problem? {
        let key = Self.canonical(path)
        guard let now = Self.fingerprint(of: key) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let before = seen[sessionId]?[key] else { return .neverRead }
        return before == now ? nil : .changedSinceRead
    }

    func forget(sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        seen.removeValue(forKey: sessionId)
    }

    static func message(for problem: Problem, tool: String, path: String) -> String {
        switch problem {
        case .neverRead:
            return "\(tool): you have not read '\(path)' in this session. Call `file_read` on it first, then edit from what it shows, so the edit matches the file as it is."
        case .changedSinceRead:
            return "\(tool): '\(path)' changed on disk after you last read it. Call `file_read` on it again, then redo the edit against the current text."
        }
    }
}
