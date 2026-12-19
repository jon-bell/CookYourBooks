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
        } catch {
            // A cancelled search (the user kept typing, the view went away) is not a
            // failure: never start the cooldown for it. URLSession reports its own
            // cancellation as `URLError(.cancelled)` rather than `CancellationError`.
            if Self.isCancellation(error) { throw CancellationError() }
            let mapped = Self.map(error)
            lastError = mapped
            coolingDownUntil = clock.now.advanced(by: failureCooldown)
            throw mapped
        }
    }

    // MARK: - Internals

    /// Races the request against `timeout` and resumes the caller as soon as either
    /// finishes (or the caller is cancelled). Unlike a task group, this never waits for
    /// the losing side: a request parked on the client's shared token refresh can't be
    /// interrupted by cancellation, so it's cancelled and left to finish on its own while
    /// the shared refresh completes independently.
    private func fetchWithTimeout(_ query: String) async throws -> [Float] {
        let client = self.client
        let timeout = self.timeout
        let race = DeadlineRace<[Float]>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Float], Error>) in
                race.install(continuation)
                let work = Task.detached {
                    do {
                        let body = try JSONSerialization.data(withJSONObject: ["query": query])
                        let data = try await client.invokeFunction(Self.functionName, jsonBody: body)
                        race.finish(.success(try Self.decode(data)))
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                let deadline = Task.detached {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    race.finish(.failure(QueryEmbedderError.timedOut))
                }
                race.attach(work, deadline)
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    static func isCancellation(_ error: any Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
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

/// One-shot resume box for `fetchWithTimeout`: the first `finish` wins, resumes the
/// waiting continuation exactly once, and cancels both racing tasks. Tolerates every
/// ordering (cancellation before `install`, a result before `attach`).
final class DeadlineRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?
    private var tasks: [Task<Void, Never>] = []

    func install(_ c: CheckedContinuation<T, Error>) {
        let ready: Result<T, Error>? = lock.withLock {
            if let result { return result }
            continuation = c
            return nil
        }
        if let ready { c.resume(with: ready) }
    }

    func attach(_ work: Task<Void, Never>, _ deadline: Task<Void, Never>) {
        let finished: Bool = lock.withLock {
            if result != nil { return true }
            tasks = [work, deadline]
            return false
        }
        if finished {
            work.cancel()
            deadline.cancel()
        }
    }

    func finish(_ r: Result<T, Error>) {
        let (c, toCancel): (CheckedContinuation<T, Error>?, [Task<Void, Never>]) = lock.withLock {
            guard result == nil else { return (nil, []) }
            result = r
            defer { continuation = nil; tasks = [] }
            return (continuation, tasks)
        }
        toCancel.forEach { $0.cancel() }
        c?.resume(with: r)
    }
}
