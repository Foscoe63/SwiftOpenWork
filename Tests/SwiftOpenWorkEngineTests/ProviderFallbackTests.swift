import XCTest
@testable import SwiftOpenWorkEngine
@testable import SwiftOpenWorkCore

final class ProviderFallbackTests: XCTestCase {

    private func target(_ name: String) -> ProviderFallback.Target {
        ProviderFallback.Target(
            provider: ModelProvider(id: name, name: name, type: .cloud, kind: .custom, baseUrl: "http://x", models: []),
            model: ModelInfo(id: name + "-m", name: name + "-m", providerId: name)
        )
    }

    private func http(_ status: Int) -> NSError { NSError(domain: "OpenAI", code: status) }

    /// Collects what reaches the user.
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [LLMStreamChunk] = []
        func add(_ c: LLMStreamChunk) { lock.lock(); chunks.append(c); lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return chunks.map(\.deltaText).joined() }
        var notices: [String] { lock.lock(); defer { lock.unlock() }; return chunks.compactMap(\.deltaNotice) }
    }

    func testWhichFailuresFallBack() {
        for status in [401, 402, 403, 408, 429, 500, 502, 503, 504, 529] {
            XCTAssertTrue(ProviderFallback.shouldFallBack(after: http(status)), "\(status)")
        }
        for status in [400, 404, 413, 422] {
            XCTAssertFalse(ProviderFallback.shouldFallBack(after: http(status)), "\(status)")
        }
        XCTAssertTrue(ProviderFallback.shouldFallBack(after: URLError(.timedOut)))
        XCTAssertTrue(ProviderFallback.shouldFallBack(after: URLError(.cannotConnectToHost)))
        XCTAssertFalse(ProviderFallback.shouldFallBack(after: URLError(.cancelled)))
        XCTAssertFalse(ProviderFallback.shouldFallBack(after: CancellationError()))
        XCTAssertFalse(ProviderFallback.shouldFallBack(after: ProviderToolsUnsupported(detail: "no tools")))
        XCTAssertFalse(ProviderFallback.shouldFallBack(after: NSError(domain: "Other", code: 7)))
    }

    func testFallsBackWhenTheFirstFailsBeforeSayingAnything() async throws {
        let sink = Sink()
        let tried = Mutex()
        try await ProviderFallback.run(targets: [target("a"), target("b")], onChunk: sink.add) { t, send in
            tried.add(t.provider.name)
            if t.provider.name == "a" {
                send(LLMStreamChunk(deltaText: "\n\n⚠️ **Provider Error (a):** 429", isFinished: true))
                throw self.http(429)
            }
            send(LLMStreamChunk(deltaText: "answer from b"))
            send(LLMStreamChunk(isFinished: true))
        }
        XCTAssertEqual(tried.items, ["a", "b"])
        XCTAssertEqual(sink.text, "answer from b", "a's error banner never reached the user")
        XCTAssertEqual(sink.notices.count, 1)
        XCTAssertTrue(sink.notices[0].contains("trying b"))
    }

    func testNeverSwitchesOnceAReplyHasStarted() async {
        let sink = Sink()
        let tried = Mutex()
        do {
            try await ProviderFallback.run(targets: [target("a"), target("b")], onChunk: sink.add) { t, send in
                tried.add(t.provider.name)
                send(LLMStreamChunk(deltaText: "half an ans"))
                throw self.http(503)
            }
            XCTFail("should have thrown")
        } catch {
            XCTAssertEqual((error as NSError).code, 503)
        }
        XCTAssertEqual(tried.items, ["a"])
        XCTAssertEqual(sink.text, "half an ans")
    }

    func testAFailureAnotherProviderCannotFixShowsTheErrorAndStops() async {
        let sink = Sink()
        let tried = Mutex()
        do {
            try await ProviderFallback.run(targets: [target("a"), target("b")], onChunk: sink.add) { t, send in
                tried.add(t.provider.name)
                send(LLMStreamChunk(deltaText: "\n\n⚠️ bad request", isFinished: true))
                throw self.http(400)
            }
            XCTFail("should have thrown")
        } catch {}
        XCTAssertEqual(tried.items, ["a"])
        XCTAssertTrue(sink.text.contains("bad request"), "the error is still shown")
    }

    func testTheLastFailureIsShownWhenEveryTargetFails() async {
        let sink = Sink()
        do {
            try await ProviderFallback.run(targets: [target("a"), target("b")], onChunk: sink.add) { t, send in
                send(LLMStreamChunk(deltaText: "\n\n⚠️ \(t.provider.name) down", isFinished: true))
                throw self.http(503)
            }
            XCTFail("should have thrown")
        } catch {}
        XCTAssertTrue(sink.text.contains("b down"))
        XCTAssertFalse(sink.text.contains("a down"))
    }

    func testResolveSkipsMissingDisabledAndTheModelInUse() {
        var a = target("a").provider; a.models = [ModelInfo(id: "m1", name: "m1", providerId: "a")]
        var b = target("b").provider; b.models = [ModelInfo(id: "m2", name: "m2", providerId: "b")]
        var off = target("off").provider; off.isEnabled = false; off.models = [ModelInfo(id: "m3", name: "m3", providerId: "off")]
        let wanted = [
            ProviderFallbackTarget(providerId: "a", modelId: "m1"),      // the one already in use
            ProviderFallbackTarget(providerId: "b", modelId: "m2"),
            ProviderFallbackTarget(providerId: "b", modelId: "gone"),    // model removed
            ProviderFallbackTarget(providerId: "off", modelId: "m3"),    // provider switched off
            ProviderFallbackTarget(providerId: "ghost", modelId: "m"),   // provider removed
        ]
        let resolved = ProviderFallback.resolve(wanted, providers: [a, b, off], excluding: (a, a.models[0]))
        XCTAssertEqual(resolved.map { $0.provider.id + "/" + $0.model.id }, ["b/m2"])
    }

    func testTheSettingRoundTripsAndOldFilesDecodeToNone() throws {
        var settings = AppSettings.default
        settings.providerFallbacks = [ProviderFallbackTarget(providerId: "a", modelId: "m")]
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.providerFallbacks, settings.providerFallbacks)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(old.providerFallbacks.isEmpty)
    }
}

private final class Mutex: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ v: String) { lock.lock(); values.append(v); lock.unlock() }
    var items: [String] { lock.lock(); defer { lock.unlock() }; return values }
}
