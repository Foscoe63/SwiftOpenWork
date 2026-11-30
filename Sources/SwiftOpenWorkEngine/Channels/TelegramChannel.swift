import Foundation

/// Talking to an agent from Telegram.
///
/// The bot polls Telegram's HTTPS API (`getUpdates`), so nothing listens on this Mac. The trust
/// boundary is the allowlist: a message is acted on only if it is a private chat whose id the owner
/// listed, and it is then treated as that person typing in the app. Everyone else is ignored, and a
/// stranger who sends `/start` is told only their own chat id so the owner can add it.
public enum TelegramChannel {

    // MARK: - Wire types

    public struct Update: Decodable, Sendable, Equatable {
        public struct Message: Decodable, Sendable, Equatable {
            public struct Chat: Decodable, Sendable, Equatable { public var id: Int64; public var type: String }
            public struct From: Decodable, Sendable, Equatable { public var id: Int64; public var is_bot: Bool? }
            public var message_id: Int
            public var date: Int
            public var chat: Chat
            public var from: From?
            public var text: String?
        }
        public var update_id: Int
        public var message: Message?
    }

    struct UpdatesResponse: Decodable { var ok: Bool; var result: [Update]? ; var description: String? }

    // MARK: - What to do with one update

    public enum Decision: Sendable, Equatable {
        /// Run `text` as the owner's request in this chat's conversation.
        case run(chatId: Int64, text: String)
        /// Start a fresh conversation for this chat.
        case reset(chatId: Int64)
        /// A chat that is not on the list asked to start: tell it its id.
        case introduce(chatId: Int64)
        case ignore
    }

    /// `allowed` is the owner's list of chat ids. Messages from before `notBefore` (the app's start)
    /// are ignored, so a backlog Telegram kept while the app was closed is not replayed as commands.
    public static func decide(_ update: Update, allowed: Set<Int64>, notBefore: Date) -> Decision {
        guard let message = update.message, message.chat.type == "private" else { return .ignore }
        if message.from?.is_bot == true { return .ignore }
        guard let raw = message.text else { return .ignore }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .ignore }
        guard Date(timeIntervalSince1970: TimeInterval(message.date)) >= notBefore else { return .ignore }

        let chatId = message.chat.id
        guard allowed.contains(chatId) else {
            return text.lowercased().hasPrefix("/start") ? .introduce(chatId: chatId) : .ignore
        }
        switch text.lowercased() {
        case "/new", "/reset", "/start": return .reset(chatId: chatId)
        default: return .run(chatId: chatId, text: String(text.prefix(8_000)))
        }
    }

    /// Telegram refuses a message over 4096 characters. Split on a line break where one is near.
    public static func split(_ text: String, limit: Int = 4_000) -> [String] {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !rest.isEmpty else { return [] }
        var parts: [String] = []
        while rest.count > limit {
            let window = rest.prefix(limit)
            let cut = window.lastIndex(of: "\n").flatMap { window.distance(from: window.startIndex, to: $0) > limit / 2 ? $0 : nil }
                ?? window.endIndex
            parts.append(String(rest[rest.startIndex..<cut]).trimmingCharacters(in: .whitespacesAndNewlines))
            rest = rest[cut...].drop(while: { $0 == "\n" })
        }
        if !rest.isEmpty { parts.append(String(rest)) }
        return parts
    }

    /// The text told to a chat that is not on the list.
    public static func introduction(chatId: Int64) -> String {
        "This bot only answers chats its owner has allowed. Your chat id is \(chatId); add it in SwiftOpenWork → Settings → Advanced → Telegram."
    }

    // MARK: - The Bot API

    public protocol Transport: Sendable {
        func updates(offset: Int, timeout: Int) async throws -> [Update]
        func send(chatId: Int64, text: String) async throws
    }

    public struct BotAPI: Transport {
        let token: String
        let baseURL: URL
        let session: URLSession

        public init(token: String, baseURL: URL = URL(string: "https://api.telegram.org")!, session: URLSession = .shared) {
            self.token = token
            self.baseURL = baseURL
            self.session = session
        }

        private func url(_ method: String) -> URL { baseURL.appendingPathComponent("bot\(token)/\(method)") }

        public func updates(offset: Int, timeout: Int) async throws -> [Update] {
            var request = URLRequest(url: url("getUpdates"))
            request.httpMethod = "POST"
            request.timeoutInterval = TimeInterval(timeout + 15)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "offset": offset, "timeout": timeout, "allowed_updates": ["message"],
            ] as [String: Any])
            let (data, _) = try await session.data(for: request)
            let decoded = try JSONDecoder().decode(UpdatesResponse.self, from: data)
            guard decoded.ok else {
                throw NSError(domain: "Telegram", code: 1, userInfo: [NSLocalizedDescriptionKey: decoded.description ?? "Telegram refused the request"])
            }
            return decoded.result ?? []
        }

        public func send(chatId: Int64, text: String) async throws {
            var request = URLRequest(url: url("sendMessage"))
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["chat_id": chatId, "text": text] as [String: Any])
            let (data, _) = try await session.data(for: request)
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["ok"] as? Bool == false {
                throw NSError(domain: "Telegram", code: 2, userInfo: [NSLocalizedDescriptionKey: object["description"] as? String ?? "sendMessage failed"])
            }
        }
    }
}
