import Foundation

// AI cover generation — native port of `apps/web/src/recipe/coverApi.ts`.
//
// Two server-side queues, both drained by the `import-worker` under the
// service role (which also stamps `cover_image_path`, so results stream back
// through the normal recipe / collection pulls):
//   - `cover_jobs_enqueue(p_scope, p_target_id)` → one job per recipe for a
//     recipe / collection / whole library (placeholders are skipped
//     server-side, `20260626000300`). Returns the queued count.
//   - `collection_cover_enqueue(p_collection_id)` → a single cookbook-style
//     cover invented from the collection title + table of contents
//     (`20260702000000`).
// `cover_kick()` wakes the worker; it raises `COVER_WORKER_NOT_CONFIGURED:`
// when the Vault worker secret is missing.

/// `CoverScope` on the web.
public enum CoverJobScope: String, Sendable, Hashable, CaseIterable {
    case recipe
    case collection
    case library
}

public enum CoverJobError: Error, Sendable, Equatable, LocalizedError {
    /// `COVER_WORKER_NOT_CONFIGURED:` — the worker's Vault secret is missing.
    case workerNotConfigured(String)

    public var errorDescription: String? {
        switch self {
        case .workerNotConfigured(let message): message
        }
    }
}

/// Counts of the caller-visible `recipe_cover_jobs` rows (web `CoverJobProgress`).
public struct CoverJobProgress: Sendable, Hashable {
    public var pending: Int
    public var claimed: Int
    public var done: Int
    public var failed: Int

    public init(pending: Int = 0, claimed: Int = 0, done: Int = 0, failed: Int = 0) {
        self.pending = pending
        self.claimed = claimed
        self.done = done
        self.failed = failed
    }

    /// Jobs still waiting on the worker.
    public var inFlight: Int { pending + claimed }
}

extension SupabaseClient {
    /// `cover_jobs_enqueue` — returns how many recipe cover jobs were queued.
    /// `targetId` is required for `.recipe` / `.collection` and ignored for `.library`.
    public func enqueueCoverJobs(scope: CoverJobScope, targetId: String? = nil) async throws -> Int {
        var body: [String: Any] = ["p_scope": scope.rawValue]
        if scope != .library {
            guard let targetId, !targetId.isEmpty else {
                throw SupabaseError.invalidResponse("A \(scope.rawValue) cover job needs a target id.")
            }
            body["p_target_id"] = targetId
        }
        let data = try await rpc("cover_jobs_enqueue", jsonBody: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
        return Self.decodeCoverCount(data)
    }

    /// `cover_kick` — wakes the cover worker. Maps the not-configured raise to
    /// `CoverJobError.workerNotConfigured` (web `OcrWorkerNotConfiguredError`).
    public func kickCoverWorker() async throws {
        do {
            _ = try await rpc("cover_kick", jsonBody: Data("{}".utf8))
        } catch SupabaseError.httpError(_, let message) where message.contains("COVER_WORKER_NOT_CONFIGURED") {
            throw CoverJobError.workerNotConfigured(Self.postgrestMessage(message))
        }
    }

    /// Enqueue + kick (web `generateCovers`). The kick only fires when
    /// something was queued; the pg_cron tick drains the tail.
    @discardableResult
    public func generateCovers(scope: CoverJobScope, targetId: String? = nil) async throws -> Int {
        let queued = try await enqueueCoverJobs(scope: scope, targetId: targetId)
        if queued > 0 { try await kickCoverWorker() }
        return queued
    }

    /// `collection_cover_enqueue` + kick (web `enqueueCollectionCover`): one AI
    /// cookbook cover for the whole collection.
    public func enqueueCollectionCover(collectionId: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["p_collection_id": collectionId])
        _ = try await rpc("collection_cover_enqueue", jsonBody: body)
        try await kickCoverWorker()
    }

    /// Cover-job status counts the caller can see (web `getCoverJobProgress`).
    public func fetchCoverJobProgress() async throws -> CoverJobProgress {
        let data = try await restSelect(table: "recipe_cover_jobs", queryItems: [
            URLQueryItem(name: "select", value: "status"),
        ])
        let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        var progress = CoverJobProgress()
        for row in rows {
            switch row["status"] as? String {
            case "PENDING": progress.pending += 1
            case "CLAIMED": progress.claimed += 1
            case "DONE": progress.done += 1
            case "FAILED": progress.failed += 1
            default: break
            }
        }
        return progress
    }

    /// Integer RPC result; anything else counts as 0 (web: `typeof data === 'number' ? data : 0`).
    private static func decodeCoverCount(_ data: Data) -> Int {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return 0 }
        if let n = value as? Int { return n }
        if let d = value as? Double, d.isFinite { return Int(d) }
        return 0
    }
}
