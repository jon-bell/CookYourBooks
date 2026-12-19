import CookYourBooksSearch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `QueryEmbedder` backed by the `embed-query` Edge Function (gte-small, 384d —
/// cosine-comparable with the stored `recipe_embeddings`).
///
/// Built so a bad network never makes search worse than literal FTS5:
/// - a hard per-call timeout (default 4 s), after which `QueryEmbedderError.timedOut` is thrown;
/// - every transport / auth / HTTP failure is mapped to a `QueryEmbedderError`, which
///   `HybridSearchEngine` catches and degrades to `mode == "fts5_fallback"`;
/// - after a failure the embedder stays "cooling down" for `failureCooldown` and throws
///   immediately, so typing while offline doesn't pay the timeout on every keystroke;
/// - an in-memory LRU of recent query vectors (default 64) makes re-searches and
///   Back-navigation free.
public actor SupabaseQueryEmbedder: QueryEmbedder {
    public static let functionName = "embed-query"
    public static let model = "gte-small"
    public static let defaultCacheCapacity = 64
    public static let defaultTimeout: Duration = .seconds(4)
    public static let defaultFailureCooldown: Duration = .seconds(30)

    private let client: SupabaseClient
    private let timeout: Duration
    private let failureCooldown: Duration
    private let cacheCapacity: Int
    private let clock = ContinuousClock()

    /// Cache keyed by the normalized query; `order` is most-recently-used last.
    private var cache: [String: [Float]] = [:]
    private var order: [String] = []
    private var coolingDownUntil: ContinuousClock.Instant?
    private var lastError: QueryEmbedderError?

    public init(
        client: SupabaseClient,
        timeout: Duration = SupabaseQueryEmbedder.defaultTimeout,
        cacheCapacity: Int = SupabaseQueryEmbedder.defaultCacheCapacity,
        failureCooldown: Duration = SupabaseQueryEmbedder.defaultFailureCooldown
    ) {
        self.client = client
        self.timeout = timeout
        self.cacheCapacity = max(0, cacheCapacity)
        self.failureCooldown = failureCooldown
    }

    /// The last failure (nil once a call succeeds). Useful for a diagnostics surface.
    public var lastFailure: QueryEmbedderError? { lastError }
    public var cachedQueryCount: Int { cache.count }

    /// Forget the failure cooldown, e.g. when reachability comes back.
    public func resetCooldown() {
        coolingDownUntil = nil
    }

    public func embed(_ text: String) async throws -> [Float] {
        let key = Self.cacheKey(text)
        guard !key.isEmpty else { throw QueryEmbedderError.unavailable("empty query") }
        if let hit = cache[key] {
            touch(key)
            return hit
        }
        if let until = coolingDownUntil, clock.now < until, let lastError {
            throw lastError
        }

        do {
            let vector = try await fetchWithTimeout(key)
            store(key, vector)
            coolingDownUntil = nil
            lastError = nil
            return vector
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let mapped = Self.map(error)
            lastError = mapped
            coolingDownUntil = clock.now.advanced(by: failureCooldown)
            throw mapped
        }
    }

    // MARK: - Internals

    private func fetchWithTimeout(_ query: String) async throws -> [Float] {
        let client = self.client
        let timeout = self.timeout
        return try await withThrowingTaskGroup(of: [Float].self) { group in
            group.addTask {
                let body = try JSONSerialization.data(withJSONObject: ["query": query])
                let data = try await client.invokeFunction(Self.functionName, jsonBody: body)
                return try Self.decode(data)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw QueryEmbedderError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw QueryEmbedderError.timedOut }
            return first
        }
    }

    static func decode(_ data: Data) throws -> [Float] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = obj["embedding"] as? [Any]
        else {
            throw QueryEmbedderError.unavailable("malformed embed-query response")
        }
        if let model = obj["model"] as? String, model != Self.model {
            throw QueryEmbedderError.unavailable("unexpected embedding model \(model)")
        }
        var out: [Float] = []
        out.reserveCapacity(raw.count)
        for value in raw {
            guard let n = value as? NSNumber else {
                throw QueryEmbedderError.unavailable("non-numeric embedding component")
            }
            out.append(n.floatValue)
        }
        guard !out.isEmpty else { throw QueryEmbedderError.unavailable("empty embedding") }
        return out
    }

    static func map(_ error: any Error) -> QueryEmbedderError {
        if let e = error as? QueryEmbedderError { return e }
        if let e = error as? SupabaseError {
            switch e {
            case .unauthenticated: return .unavailable("not signed in")
            case .httpError(404, _): return .unavailable("embed-query is not deployed")
            case .httpError(let code, _): return .unavailable("HTTP \(code)")
            case .invalidResponse(let msg): return .unavailable(msg)
            }
        }
        if let e = error as? URLError {
            return e.code == .timedOut ? .timedOut : .unavailable("offline (\(e.code.rawValue))")
        }
        return .unavailable(String(describing: error))
    }

    static func cacheKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }

    private func touch(_ key: String) {
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
        order.append(key)
    }

    private func store(_ key: String, _ vector: [Float]) {
        guard cacheCapacity > 0 else { return }
        cache[key] = vector
        touch(key)
        while order.count > cacheCapacity {
            cache.removeValue(forKey: order.removeFirst())
        }
    }
}
