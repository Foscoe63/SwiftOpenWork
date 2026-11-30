import Foundation
import SwiftOpenWorkCore

/// Trying the next model when a provider fails before it has said anything.
///
/// A rate limit, an outage or an empty account used to end the turn on an error banner even though
/// another provider was configured and would have answered. Fallbacks are tried only while nothing
/// has reached the user from the failed attempt: once a token or a tool call has streamed, switching
/// would splice two models' answers together, so the error is shown instead.
enum ProviderFallback {

    struct Target: Sendable {
        let provider: ModelProvider
        let model: ModelInfo
    }

    /// Whether a failure is the provider's, so another provider might succeed. A cancelled request,
    /// a model that cannot take tools and a malformed request fail the same way anywhere.
    static func shouldFallBack(after error: Error) -> Bool {
        if error is CancellationError || error is ProviderToolsUnsupported { return false }
        if let url = error as? URLError {
            switch url.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                 .notConnectedToInternet, .dnsLookupFailed, .secureConnectionFailed:
                return true
            default:
                return false
            }
        }
        let ns = error as NSError
        // `ProviderHTTP` reports a refused request as an NSError whose code is the HTTP status.
        // 401-403 and 402 are this provider's key or credit, which another one may not share.
        if [401, 402, 403, 408, 429, 500, 502, 503, 504, 529].contains(ns.code), ns.domain != NSURLErrorDomain {
            return true
        }
        // The router's own "local backend failed to start" errors.
        return ns.domain == "ProviderRouter"
    }

    /// Holds a failed attempt's output back until the attempt has produced something real, so a
    /// failure that is about to be covered by a fallback never shows its error banner.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [LLMStreamChunk] = []
        private var committed = false
        private let forward: @Sendable (LLMStreamChunk) -> Void

        init(forward: @escaping @Sendable (LLMStreamChunk) -> Void) { self.forward = forward }

        var hasCommitted: Bool { lock.lock(); defer { lock.unlock() }; return committed }

        /// Answer text, reasoning or a tool call. Status notices and the router's `⚠️` banners are not.
        static func isContent(_ chunk: LLMStreamChunk) -> Bool {
            if !chunk.toolCalls.isEmpty || !chunk.thinkingBlocks.isEmpty { return true }
            if let reasoning = chunk.deltaReasoning, !reasoning.isEmpty { return true }
            return !chunk.deltaText.isEmpty && !chunk.deltaText.hasPrefix("\n\n⚠️")
        }

        func receive(_ chunk: LLMStreamChunk) {
            lock.lock(); defer { lock.unlock() }
            if committed { forward(chunk); return }
            if Self.isContent(chunk) {
                committed = true
                held.forEach(forward)
                held = []
                forward(chunk)
            } else {
                held.append(chunk)
            }
        }

        /// Let through what was held back: the last attempt's error banner, or a reply that was empty.
        func flush() {
            lock.lock(); defer { lock.unlock() }
            held.forEach(forward)
            held = []
        }

        func discard() {
            lock.lock(); defer { lock.unlock() }
            held = []
        }
    }

    /// Run `targets` in order (the chosen model first) until one answers or fails in a way another
    /// cannot help. `attempt` streams one target into the chunk handler it is given.
    static func run(
        targets: [Target],
        onChunk: @escaping @Sendable (LLMStreamChunk) -> Void,
        attempt: (Target, @escaping @Sendable (LLMStreamChunk) -> Void) async throws -> Void
    ) async throws {
        for (index, target) in targets.enumerated() {
            let gate = Gate(forward: onChunk)
            do {
                try await attempt(target) { gate.receive($0) }
                gate.flush()
                return
            } catch {
                let next = index + 1 < targets.count ? targets[index + 1] : nil
                guard let next, !gate.hasCommitted, shouldFallBack(after: error) else {
                    gate.flush()
                    throw error
                }
                gate.discard()
                onChunk(LLMStreamChunk(deltaNotice:
                    "\(target.provider.name) failed (\(error.localizedDescription)); trying \(next.provider.name) · \(next.model.name)"))
            }
        }
    }

    /// The fallbacks the settings name, resolved against the configured providers. Anything that no
    /// longer exists, is switched off, or is the model already in use is left out.
    static func resolve(
        _ fallbacks: [ProviderFallbackTarget],
        providers: [ModelProvider],
        excluding primary: (provider: ModelProvider, model: ModelInfo)
    ) -> [Target] {
        fallbacks.compactMap { entry in
            guard let provider = providers.first(where: { $0.id == entry.providerId }), provider.isEnabled else { return nil }
            guard let model = provider.models.first(where: { $0.id == entry.modelId }) else { return nil }
            if provider.id == primary.provider.id && model.id == primary.model.id { return nil }
            return Target(provider: provider, model: model)
        }
    }
}
