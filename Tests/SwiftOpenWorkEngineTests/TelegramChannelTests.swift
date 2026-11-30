import XCTest
@testable import SwiftOpenWorkEngine
@testable import SwiftOpenWorkCore

final class TelegramChannelTests: XCTestCase {
    private let now = Date()

    private func update(chat: Int64, type: String = "private", text: String?, isBot: Bool = false, ageSeconds: Double = 0, id: Int = 1) -> TelegramChannel.Update {
        TelegramChannel.Update(
            update_id: id,
            message: .init(
                message_id: id,
                date: Int(now.timeIntervalSince1970 - ageSeconds),
                chat: .init(id: chat, type: type),
                from: .init(id: chat, is_bot: isBot),
                text: text
            )
        )
    }

    private func decide(_ u: TelegramChannel.Update, allowed: Set<Int64> = [42]) -> TelegramChannel.Decision {
        TelegramChannel.decide(u, allowed: allowed, notBefore: now.addingTimeInterval(-60))
    }

    func testAnAllowedPrivateChatRunsItsMessage() {
        XCTAssertEqual(decide(update(chat: 42, text: "  build it  ")), .run(chatId: 42, text: "build it"))
    }

    func testEveryoneElseIsIgnored() {
        XCTAssertEqual(decide(update(chat: 7, text: "do something")), .ignore)
        XCTAssertEqual(decide(update(chat: 42, type: "group", text: "hi")), .ignore, "groups are never answered, even with an allowed id")
        XCTAssertEqual(decide(update(chat: 42, text: "hi", isBot: true)), .ignore)
        XCTAssertEqual(decide(update(chat: 42, text: nil)), .ignore)
        XCTAssertEqual(decide(update(chat: 42, text: "   ")), .ignore)
        XCTAssertEqual(decide(update(chat: 42, text: "hi"), allowed: []), .ignore, "an empty list answers nobody")
    }

    func testAStrangerWhoStartsTheBotIsToldOnlyTheirChatId() {
        XCTAssertEqual(decide(update(chat: 7, text: "/start")), .introduce(chatId: 7))
        let reply = TelegramChannel.introduction(chatId: 7)
        XCTAssertTrue(reply.contains("7"))
        XCTAssertFalse(reply.lowercased().contains("token"))
    }

    func testNewStartsAFreshConversation() {
        XCTAssertEqual(decide(update(chat: 42, text: "/new")), .reset(chatId: 42))
        XCTAssertEqual(decide(update(chat: 42, text: "/RESET")), .reset(chatId: 42))
    }

    func testABacklogFromBeforeTheAppStartedIsNotReplayed() {
        XCTAssertEqual(decide(update(chat: 42, text: "delete everything", ageSeconds: 3_600)), .ignore)
    }

    func testAVeryLongMessageIsClipped() {
        guard case .run(_, let text) = decide(update(chat: 42, text: String(repeating: "x", count: 50_000))) else { return XCTFail() }
        XCTAssertEqual(text.count, 8_000)
    }

    func testSplitKeepsEveryPieceUnderTheLimitAndLosesNothing() {
        let line = String(repeating: "a", count: 99)
        let text = (0..<200).map { _ in line }.joined(separator: "\n")
        let parts = TelegramChannel.split(text, limit: 1_000)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 1_000 })
        XCTAssertGreaterThan(parts.count, 1)
        XCTAssertEqual(parts.joined(separator: "\n").filter { $0 == "a" }.count, 99 * 200)
        XCTAssertEqual(TelegramChannel.split("short"), ["short"])
        XCTAssertEqual(TelegramChannel.split("   "), [])
        let unbroken = TelegramChannel.split(String(repeating: "z", count: 2_500), limit: 1_000)
        XCTAssertEqual(unbroken.map(\.count), [1_000, 1_000, 500])
    }

    func testUpdatesDecodeFromTelegramJSON() throws {
        let json = #"{"ok":true,"result":[{"update_id":9,"message":{"message_id":3,"date":1700000000,"chat":{"id":42,"type":"private"},"from":{"id":42,"is_bot":false},"text":"hi"}}]}"#
        let decoded = try JSONDecoder().decode(TelegramChannel.UpdatesResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.result?.first?.message?.text, "hi")
        XCTAssertEqual(decoded.result?.first?.update_id, 9)
    }

    func testTheSettingsDefaultToOffAndOldFilesDecode() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(old.telegramChannelEnabled)
        XCTAssertTrue(old.telegramAllowedChatIds.isEmpty)
        var settings = AppSettings.default
        settings.telegramAllowedChatIds = [42, 9_000_000_000]
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.telegramAllowedChatIds, [42, 9_000_000_000])
    }
}
