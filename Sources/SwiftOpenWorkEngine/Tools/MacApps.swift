import Contacts
import EventKit
import Foundation

public enum MacAppsError: Error, LocalizedError, Sendable, Equatable {
    case denied(String)
    case missing(String)
    case failed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .denied(let app):
            return "\(app) access was not granted. Allow GrizzyBot under System Settings → Privacy & Security, then try again."
        case .missing(let what): return "\(what) is required."
        case .failed(let message): return message.isEmpty ? "The request failed." : message
        case .timedOut: return "The app did not answer in time."
        }
    }
}

/// Built-in tools for the Mac's own apps (ported from GrizzyBot's `AppleApps`): Reminders, Calendar, Contacts, Notes, Music and Mail.
///
/// Reminders, Calendar and Contacts use EventKit and Contacts.framework. Notes, Music and Mail
/// go through `osascript`, with every value passed as an `argv` item and never spliced into
/// script text, so a note title or a search string cannot become code. Each tool takes an
/// `action`, which keeps the model's tool list short.
public enum MacApps {
    public static let toolIds = [
        "apple_reminders", "apple_calendar", "apple_contacts", "apple_notes", "apple_music", "apple_mail",
    ]

    /// SwiftOpenWork asks for approval per tool, so each action is its own tool name: reads need none,
    /// changes do. The value is the (app tool, action) the shared runner takes.
    public static let toolNames: [String: (tool: String, action: String)] = [
        "mac_reminders_list": ("apple_reminders", "list"),
        "mac_reminders_add": ("apple_reminders", "add"),
        "mac_reminders_complete": ("apple_reminders", "complete"),
        "mac_calendar_list": ("apple_calendar", "list"),
        "mac_calendar_add": ("apple_calendar", "add"),
        "mac_contacts_search": ("apple_contacts", "search"),
        "mac_notes_search": ("apple_notes", "search"),
        "mac_notes_read": ("apple_notes", "read"),
        "mac_notes_create": ("apple_notes", "create"),
        "mac_music": ("apple_music", ""),
        "mac_mail_unread": ("apple_mail", "unread"),
    ]

    /// Tools whose results carry text somebody else wrote (a note, an email, a contact's notes).
    public static let outsideContentToolIds: Set<String> = ["apple_notes", "apple_mail", "apple_contacts"]

    public static func isAppleTool(_ id: String) -> Bool { toolIds.contains(id) }

    /// Actions that change something. These go through approval; reads do not.
    public static func isWrite(tool: String, action: String) -> Bool {
        switch tool {
        case "apple_reminders": return ["add", "complete"].contains(action)
        case "apple_calendar": return action == "add"
        case "apple_notes": return action == "create"
        case "apple_music": return action != "status"
        default: return false
        }
    }

    /// The approval key: `apple.<app>.<action>`.
    public static func approvalKey(tool: String, action: String) -> String {
        "apple.\(tool.replacingOccurrences(of: "apple_", with: "")).\(action)"
    }

    public static func defaultAction(for tool: String) -> String {
        switch tool {
        case "apple_music": return "status"
        case "apple_mail": return "unread"
        case "apple_notes", "apple_contacts": return "search"
        default: return "list"
        }
    }

    // MARK: Dispatch

    public static func run(tool: String, args: [String: String]) async throws -> String {
        let action = (args["action"] ?? defaultAction(for: tool)).lowercased()
        switch tool {
        case "apple_reminders": return try await reminders(action: action, args: args)
        case "apple_calendar": return try await calendar(action: action, args: args)
        case "apple_contacts": return try await contacts(action: action, args: args)
        case "apple_notes": return try await notes(action: action, args: args)
        case "apple_music": return try await music(action: action)
        case "apple_mail": return try await mail(action: action, args: args)
        default: throw MacAppsError.failed("Unknown Apple app tool \(tool).")
        }
    }

    // MARK: Dates

    static func parseDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return date }
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    static func display(_ date: Date, allDay: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = allDay ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func limit(_ args: [String: String], default value: Int = 20) -> Int {
        min(max(Int(args["limit"] ?? "") ?? value, 1), 100)
    }

    // MARK: Reminders (EventKit)

    private static func reminders(action: String, args: [String: String]) async throws -> String {
        let store = EKEventStore()
        guard (try? await store.requestFullAccessToReminders()) == true else {
            throw MacAppsError.denied("Reminders")
        }
        switch action {
        case "list":
            let calendars: [EKCalendar]? = args["list"].flatMap { name in
                let match = store.calendars(for: .reminder).filter { $0.title.caseInsensitiveCompare(name) == .orderedSame }
                return match.isEmpty ? nil : match
            }
            let predicate = store.predicateForIncompleteReminders(
                withDueDateStarting: nil, ending: nil, calendars: calendars
            )
            let found: [ReminderRow] = await withCheckedContinuation { continuation in
                store.fetchReminders(matching: predicate) { items in
                    continuation.resume(returning: (items ?? []).map {
                        ReminderRow(
                            id: $0.calendarItemIdentifier, title: $0.title ?? "(untitled)",
                            list: $0.calendar.title, due: $0.dueDateComponents?.date
                        )
                    })
                }
            }
            guard !found.isEmpty else { return "No open reminders." }
            return found.sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
                .prefix(limit(args, default: 30))
                .map { "\($0.id) | \($0.title) | list: \($0.list)" + ($0.due.map { " | due \(display($0))" } ?? "") }
                .joined(separator: "\n")
        case "add":
            guard let title = args["title"], !title.isEmpty else { throw MacAppsError.missing("title") }
            let reminder = EKReminder(eventStore: store)
            reminder.title = title
            reminder.notes = args["notes"]
            let requested = args["list"].flatMap { name in
                store.calendars(for: .reminder).first { $0.title.caseInsensitiveCompare(name) == .orderedSame }
            }
            guard let calendar = requested ?? store.defaultCalendarForNewReminders() else {
                throw MacAppsError.failed("No Reminders list is available.")
            }
            reminder.calendar = calendar
            if let due = args["due"].flatMap(parseDate) {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: due
                )
            }
            try store.save(reminder, commit: true)
            return "Added reminder “\(title)” to \(calendar.title)."
        case "complete":
            guard let id = args["id"], !id.isEmpty else { throw MacAppsError.missing("id (from list)") }
            guard let item = store.calendarItem(withIdentifier: id) as? EKReminder else {
                throw MacAppsError.failed("No reminder with that id.")
            }
            item.isCompleted = true
            try store.save(item, commit: true)
            return "Completed “\(item.title ?? "reminder")”."
        default:
            throw MacAppsError.failed("Unknown reminders action \(action). Use list, add or complete.")
        }
    }

    private struct ReminderRow: Sendable {
        var id: String
        var title: String
        var list: String
        var due: Date?
    }

    // MARK: Calendar (EventKit)

    private static func calendar(action: String, args: [String: String]) async throws -> String {
        let store = EKEventStore()
        guard (try? await store.requestFullAccessToEvents()) == true else {
            throw MacAppsError.denied("Calendar")
        }
        switch action {
        case "list":
            let start = args["start"].flatMap(parseDate) ?? Calendar.current.startOfDay(for: Date())
            let days = min(max(Int(args["days"] ?? "") ?? 7, 1), 90)
            let end = args["end"].flatMap(parseDate) ?? Calendar.current.date(byAdding: .day, value: days, to: start)!
            let events = store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil))
                .sorted { $0.startDate < $1.startDate }
            guard !events.isEmpty else { return "No events in that range." }
            return events.prefix(limit(args, default: 40)).map { event in
                var line = "\(display(event.startDate, allDay: event.isAllDay)) → \(display(event.endDate, allDay: event.isAllDay)) | \(event.title ?? "(untitled)") | \(event.calendar.title)"
                if let location = event.location, !location.isEmpty { line += " | at \(location)" }
                return line
            }.joined(separator: "\n")
        case "add":
            guard let title = args["title"], !title.isEmpty else { throw MacAppsError.missing("title") }
            guard let start = args["start"].flatMap(parseDate) else {
                throw MacAppsError.missing("start (ISO 8601, for example 2026-12-01T14:00)")
            }
            let event = EKEvent(eventStore: store)
            event.title = title
            event.startDate = start
            event.endDate = args["end"].flatMap(parseDate) ?? start.addingTimeInterval(3600)
            event.location = args["location"]
            event.notes = args["notes"]
            let named = args["calendar"].flatMap { name in
                store.calendars(for: .event).first { $0.title.caseInsensitiveCompare(name) == .orderedSame && $0.allowsContentModifications }
            }
            guard let target = named ?? store.defaultCalendarForNewEvents else {
                throw MacAppsError.failed("No writable calendar is available.")
            }
            event.calendar = target
            try store.save(event, span: .thisEvent, commit: true)
            return "Added “\(title)” on \(display(start)) to \(target.title)."
        default:
            throw MacAppsError.failed("Unknown calendar action \(action). Use list or add.")
        }
    }

    // MARK: Contacts

    private static func contacts(action: String, args: [String: String]) async throws -> String {
        guard action == "search" else { throw MacAppsError.failed("Contacts supports only search.") }
        guard let query = args["query"], !query.isEmpty else { throw MacAppsError.missing("query") }
        let store = CNContactStore()
        guard (try? await store.requestAccess(for: .contacts)) == true else {
            throw MacAppsError.denied("Contacts")
        }
        let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactEmailAddressesKey as CNKeyDescriptor, CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
        ]
        let found = try store.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: query), keysToFetch: keys)
        guard !found.isEmpty else { return "No contacts match “\(query)”." }
        return found.prefix(limit(args, default: 10)).map { contact in
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? "(no name)"
            var parts = [name]
            if !contact.organizationName.isEmpty { parts.append(contact.organizationName) }
            parts += contact.emailAddresses.map { $0.value as String }
            parts += contact.phoneNumbers.map { $0.value.stringValue }
            return parts.joined(separator: " | ")
        }.joined(separator: "\n")
    }

    // MARK: Notes, Music, Mail (AppleScript)

    private static func notes(action: String, args: [String: String]) async throws -> String {
        switch action {
        case "search":
            guard let query = args["query"], !query.isEmpty else { throw MacAppsError.missing("query") }
            let out = try await osascript(Scripts.notesSearch, args: [query, String(limit(args, default: 10))])
            return out.isEmpty ? "No notes match “\(query)”." : out
        case "read":
            guard let title = args["title"], !title.isEmpty else { throw MacAppsError.missing("title") }
            let out = try await osascript(Scripts.notesRead, args: [title])
            return out.isEmpty ? "No note titled “\(title)”." : String(out.prefix(20_000))
        case "create":
            guard let title = args["title"], !title.isEmpty else { throw MacAppsError.missing("title") }
            _ = try await osascript(Scripts.notesCreate, args: [title, htmlBody(args["body"] ?? "")])
            return "Created note “\(title)”."
        default:
            throw MacAppsError.failed("Unknown notes action \(action). Use search, read or create.")
        }
    }

    static func htmlBody(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\n", with: "<br>")
    }

    private static func music(action: String) async throws -> String {
        guard let command = Scripts.musicCommands[action] else {
            throw MacAppsError.failed("Unknown music action \(action). Use status, play, pause, next or previous.")
        }
        return try await osascript(command, args: [])
    }

    private static func mail(action: String, args: [String: String]) async throws -> String {
        guard action == "unread" else { throw MacAppsError.failed("Mail supports only unread (read-only).") }
        let out = try await osascript(Scripts.mailUnread, args: [String(limit(args, default: 10))], timeout: 45)
        return out.isEmpty ? "No unread mail in the inbox." : out
    }

    enum Scripts {
        static let notesSearch = """
        on run argv
            set q to item 1 of argv
            set maxN to (item 2 of argv) as integer
            set out to ""
            set n to 0
            tell application "Notes"
                repeat with theNote in (notes whose name contains q)
                    set out to out & (name of theNote) & " | " & (modification date of theNote as string) & linefeed
                    set n to n + 1
                    if n ≥ maxN then exit repeat
                end repeat
            end tell
            return out
        end run
        """
        static let notesRead = """
        on run argv
            tell application "Notes"
                set hits to (notes whose name is (item 1 of argv))
                if (count of hits) is 0 then return ""
                return plaintext of (item 1 of hits)
            end tell
        end run
        """
        static let notesCreate = """
        on run argv
            tell application "Notes"
                make new note with properties {name:(item 1 of argv), body:(item 2 of argv)}
            end tell
            return "ok"
        end run
        """
        static let mailUnread = """
        on run argv
            set maxN to (item 1 of argv) as integer
            set out to ""
            set n to 0
            tell application "Mail"
                repeat with m in (messages of inbox whose read status is false)
                    set out to out & (date received of m as string) & " | " & (sender of m) & " | " & (subject of m) & linefeed
                    set n to n + 1
                    if n ≥ maxN then exit repeat
                end repeat
            end tell
            return out
        end run
        """
        static let musicCommands: [String: String] = [
            "status": """
            tell application "Music"
                if player state is stopped then return "Music is stopped."
                return (player state as string) & ": " & (name of current track) & " — " & (artist of current track)
            end tell
            """,
            "play": "tell application \"Music\" to play\nreturn \"Playing.\"",
            "pause": "tell application \"Music\" to pause\nreturn \"Paused.\"",
            "next": "tell application \"Music\" to next track\nreturn \"Skipped to the next track.\"",
            "previous": "tell application \"Music\" to previous track\nreturn \"Went back a track.\"",
        ]
    }

    /// `osascript -e <script> <args…>`. The script is a fixed string from `Scripts`; values only
    /// ever arrive through `argv`.
    static func osascript(_ script: String, args: [String], timeout: TimeInterval = 30) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try osascriptBlocking(script, args: args, timeout: timeout)
        }.value
    }

    /// Synchronous on purpose: draining two pipes needs `DispatchGroup.wait`, which async code cannot call.
    private static func osascriptBlocking(_ script: String, args: [String], timeout: TimeInterval) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script] + args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()

        let group = DispatchGroup()
        let box = MacAppOutputBox()
        for (pipe, isStdout) in [(outPipe, true), (errPipe, false)] {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                box.set(String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "", isStdout: isStdout)
                group.leave()
            }
        }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        process.waitUntilExit()
        let wasTimeout = timer.isCancelled == false && process.terminationReason == .uncaughtSignal
        timer.cancel()
        group.wait()

        if wasTimeout { throw MacAppsError.timedOut }
        guard process.terminationStatus == 0 else {
            let message = box.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if message.contains("-1743") || message.lowercased().contains("not authorized") {
                throw MacAppsError.denied("Automation for that app")
            }
            throw MacAppsError.failed(message)
        }
        return box.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Two background readers write here; a lock is cheaper than threading a queue through for two strings.
final class MacAppOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var out = ""
    private var err = ""

    func set(_ value: String, isStdout: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if isStdout { out = value } else { err = value }
    }

    var stdout: String { lock.lock(); defer { lock.unlock() }; return out }
    var stderr: String { lock.lock(); defer { lock.unlock() }; return err }
}
