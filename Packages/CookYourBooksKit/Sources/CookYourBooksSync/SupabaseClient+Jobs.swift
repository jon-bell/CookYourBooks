import Foundation

// Activity feed (background jobs monitor) — port of `apps/web/src/jobs/`
// (`api.ts`, `format.ts`, `queries.ts`). ONLINE-only reporting surface: reads
// the security-invoker `batch_jobs_report` view (RLS scopes rows to the caller
// + their household), exactly like the LLM Cost Center; never the local cache.
//
// Also hosts the small recipe-page online helpers that sit beside it:
// original-scan lookup (`RecipeScanDialog.tsx`) and AI cover generation /
// cover removal (`recipe/coverApi.ts`).

// MARK: - Model

public enum BatchJobKind: String, Sendable, Codable, Hashable, CaseIterable {
    case ocr, bakeoff, rewrite, remix, embedding, cover

    /// `KIND_LABEL` in `jobs/format.ts`.
    public var label: String {
        switch self {
        case .ocr: "OCR import"
        case .bakeoff: "Model bake-off"
        case .rewrite: "Step rewrite"
        case .remix: "Recipe Remix"
        case .embedding: "Embedding"
        case .cover: "Cover image"
        }
    }

    /// Cancel is only wired for kinds with a meaningful owner action (`CANCEL_RPC`).
    public var cancelRPC: String? {
        switch self {
        case .rewrite: "rewrite_cancel"
        case .remix: "remix_cancel"
        case .cover: "cover_cancel"
        case .ocr, .bakeoff, .embedding: nil
        }
    }

    /// `RETRY_RPC` in `jobs/api.ts`.
    public var retryRPC: String? {
        switch self {
        case .rewrite: "rewrite_retry"
        case .remix: "remix_retry"
        case .cover: "cover_retry"
        case .ocr, .bakeoff, .embedding: nil
        }
    }

    public var canCancel: Bool { cancelRPC != nil }
    public var canRetry: Bool { retryRPC != nil }

    /// Kinds whose `llm_usage_report.id` is the job id (cost enrichment).
    var hasPerJobUsage: Bool { self == .rewrite || self == .remix || self == .bakeoff }
}

public enum BatchJobStatus: String, Sendable, Codable, Hashable, CaseIterable {
    case pending, running, done, failed

    /// `STATUS_LABEL` in `jobs/format.ts`.
    public var label: String {
        switch self {
        case .pending: "Queued"
        case .running: "Running"
        case .done: "Done"
        case .failed: "Failed"
        }
    }

    /// Queued or actively running — the user may still be waiting on it.
    public var isInFlight: Bool { self == .pending || self == .running }
}

/// Per-job LLM usage joined from `llm_usage_report` (rewrite / remix / bake-off).
public struct BatchJobUsage: Sendable, Hashable {
    public let provider: String?
    public let model: String?
    public let promptTokens: Int
    public let completionTokens: Int
    public let costUsdMicros: Int64
    public let latencyMs: Int

    public init(provider: String?, model: String?, promptTokens: Int, completionTokens: Int, costUsdMicros: Int64, latencyMs: Int) {
        self.provider = provider
        self.model = model
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.costUsdMicros = costUsdMicros
        self.latencyMs = latencyMs
    }

    public var totalTokens: Int { promptTokens + completionTokens }
}

/// One row of `public.batch_jobs_report` (one job; OCR aggregated per batch).
public struct BatchJobRow: Sendable, Hashable, Identifiable, Decodable {
    public let kind: BatchJobKind
    public let jobId: String
    public let ownerId: String
    public let householdId: String?
    public let requestedBy: String?
    public let status: BatchJobStatus
    public let createdAt: String
    public let updatedAt: String
    public let attempts: Int?
    public let lastError: String?
    /// `recipe` | `batch` | nil (bake-off: `target_id` is the run id).
    public let targetKind: String?
    public let targetId: String?
    public let pendingCount: Int?
    public let doneCount: Int?
    public let failedCount: Int?
    public var usage: BatchJobUsage?

    /// Unique across arms (ids are only unique per source table).
    public var id: String { "\(kind.rawValue)-\(jobId)" }

    enum CodingKeys: String, CodingKey {
        case kind, status, attempts
        case jobId = "id"
        case ownerId = "owner_id"
        case householdId = "household_id"
        case requestedBy = "requested_by"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastError = "last_error"
        case targetKind = "target_kind"
        case targetId = "target_id"
        case pendingCount = "pending_count"
        case doneCount = "done_count"
        case failedCount = "failed_count"
    }

    public init(
        kind: BatchJobKind, jobId: String, ownerId: String, householdId: String? = nil,
        requestedBy: String? = nil, status: BatchJobStatus, createdAt: String, updatedAt: String,
        attempts: Int? = nil, lastError: String? = nil, targetKind: String? = nil, targetId: String? = nil,
        pendingCount: Int? = nil, doneCount: Int? = nil, failedCount: Int? = nil, usage: BatchJobUsage? = nil
    ) {
        self.kind = kind
        self.jobId = jobId
        self.ownerId = ownerId
        self.householdId = householdId
        self.requestedBy = requestedBy
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.attempts = attempts
        self.lastError = lastError
        self.targetKind = targetKind
        self.targetId = targetId
        self.pendingCount = pendingCount
        self.doneCount = doneCount
        self.failedCount = failedCount
        self.usage = usage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(BatchJobKind.self, forKey: .kind)
        jobId = try c.decode(String.self, forKey: .jobId)
        ownerId = try c.decode(String.self, forKey: .ownerId)
        householdId = try c.decodeIfPresent(String.self, forKey: .householdId)
        requestedBy = try c.decodeIfPresent(String.self, forKey: .requestedBy)
        status = try c.decode(BatchJobStatus.self, forKey: .status)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? createdAt
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        targetKind = try c.decodeIfPresent(String.self, forKey: .targetKind)
        targetId = try c.decodeIfPresent(String.self, forKey: .targetId)
        pendingCount = try c.decodeIfPresent(Int.self, forKey: .pendingCount)
        doneCount = try c.decodeIfPresent(Int.self, forKey: .doneCount)
        failedCount = try c.decodeIfPresent(Int.self, forKey: .failedCount)
        usage = nil
    }

    /// The person to attribute the row to (cover jobs: the initiator).
    public var attributedUserId: String { requestedBy ?? ownerId }

    /// The caller owns / started it — only then are Cancel / Retry offered.
    public func isMine(_ userId: String) -> Bool { ownerId == userId || requestedBy == userId }

    public func showsCancel(for userId: String) -> Bool { isMine(userId) && kind.canCancel && status.isInFlight }
    public func showsRetry(for userId: String) -> Bool { isMine(userId) && kind.canRetry && status == .failed }

    /// A user-visible failure message (`CANCELLED` is the cancel sentinel, not an error).
    public var displayError: String? {
        guard status == .failed, let lastError, !lastError.isEmpty, lastError != "CANCELLED" else { return nil }
        return lastError
    }

    public var isCancelled: Bool { status == .failed && lastError == "CANCELLED" }

    /// "12/40 pages, 1 failed" for the OCR batch arm.
    public var ocrSummary: String? {
        guard kind == .ocr else { return nil }
        let pending = pendingCount ?? 0, done = doneCount ?? 0, failed = failedCount ?? 0
        let total = pending + done + failed
        return "\(done)/\(total) pages\(failed > 0 ? ", \(failed) failed" : "")"
    }

    public var recipeTargetId: String? { targetKind == "recipe" ? targetId : nil }
    public var batchTargetId: String? { targetKind == "batch" ? targetId : nil }

    /// Wall-clock seconds from enqueue to last activity (nil when unparseable).
    public var durationSeconds: TimeInterval? {
        guard let start = JobsFormat.parseTimestamp(createdAt),
              let end = JobsFormat.parseTimestamp(updatedAt) else { return nil }
        return max(0, end.timeIntervalSince(start))
    }
}

/// Filter chips on the Activity screen.
public enum JobsFeedFilter: String, Sendable, Hashable, CaseIterable, Identifiable {
    case all, active, completed, failed

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All"
        case .active: "Active"
        case .completed: "Completed"
        case .failed: "Failed"
        }
    }

    public func matches(_ row: BatchJobRow) -> Bool {
        switch self {
        case .all: true
        case .active: row.status.isInFlight
        case .completed: row.status == .done
        case .failed: row.status == .failed
        }
    }
}

// MARK: - Formatting (pure, testable — `jobs/format.ts`)

public enum JobsFormat {
    /// Poll every 5s while anything is queued/running, 30s when idle.
    public static let activePollSeconds: TimeInterval = 5
    public static let idlePollSeconds: TimeInterval = 30

    public static func pollInterval(for rows: [BatchJobRow]) -> TimeInterval {
        rows.contains { $0.status.isInFlight } ? activePollSeconds : idlePollSeconds
    }

    /// In-flight first, then newest activity first (`sortJobsForFeed`). Stable
    /// on ties by id so the list doesn't shuffle between polls.
    public static func sortForFeed(_ rows: [BatchJobRow]) -> [BatchJobRow] {
        rows.sorted { a, b in
            let af = a.status.isInFlight ? 0 : 1
            let bf = b.status.isInFlight ? 0 : 1
            if af != bf { return af < bf }
            let at = parseTimestamp(a.updatedAt), bt = parseTimestamp(b.updatedAt)
            if let at, let bt, at != bt { return at > bt }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.id < b.id
        }
    }

    public static func counts(_ rows: [BatchJobRow]) -> [JobsFeedFilter: Int] {
        Dictionary(uniqueKeysWithValues: JobsFeedFilter.allCases.map { f in (f, rows.filter(f.matches).count) })
    }

    /// Compact relative time ("just now", "5m ago", "3h ago", "2d ago").
    public static func timeAgo(_ iso: String, now: Date = Date()) -> String {
        guard let date = parseTimestamp(iso) else { return "" }
        let secs = max(0, now.timeIntervalSince(date))
        if secs < 60 { return "just now" }
        let mins = Int(secs / 60)
        if mins < 60 { return "\(mins)m ago" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    /// "850ms", "12s", "3m 05s", "1h 02m".
    public static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        if seconds < 1 { return "\(Int((seconds * 1000).rounded()))ms" }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        if total < 3600 { return String(format: "%dm %02ds", total / 60, total % 60) }
        return String(format: "%dh %02dm", total / 3600, (total % 3600) / 60)
    }

    /// USD from micro-dollars, matching the Cost Center's precision for tiny amounts.
    public static func cost(micros: Int64) -> String {
        let usd = Double(micros) / 1_000_000
        if micros == 0 { return "$0.00" }
        if usd < 0.01 { return String(format: "$%.4f", usd) }
        return String(format: "$%.2f", usd)
    }

    /// "1,234 tok" / "12.3k tok".
    public static func tokens(_ n: Int) -> String {
        if n >= 10_000 { return String(format: "%.1fk tok", Double(n) / 1000) }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US_POSIX")
        f.groupingSeparator = ","
        f.usesGroupingSeparator = true
        return "\(f.string(from: NSNumber(value: n)) ?? String(n)) tok"
    }

    /// Postgres `timestamptz` JSON ("2026-12-19T10:00:00.123456+00:00" or "…Z").
    public static func parseTimestamp(_ s: String) -> Date? {
        guard !s.isEmpty else { return nil }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: s) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: s) { return d }
        // Microsecond precision: trim the fraction to milliseconds and retry.
        if let dot = s.firstIndex(of: ".") {
            let afterDot = s[s.index(after: dot)...]
            let digits = afterDot.prefix { $0.isNumber }
            let rest = afterDot.dropFirst(digits.count)
            let trimmed = String(s[..<dot]) + "." + String(digits.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0) + rest
            return frac.date(from: trimmed)
        }
        return nil
    }
}

// MARK: - Client

extension SupabaseClient {
    /// Jobs the caller can see (own + household-shared), newest activity first
    /// (`listBatchJobs`). Done embeddings are dropped at the source (pure noise).
    /// Rewrite / remix / bake-off rows are best-effort enriched with LLM usage.
    public func listBatchJobs(from: String? = nil, limit: Int = 500) async throws -> [BatchJobRow] {
        var q = [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "or", value: "(kind.neq.embedding,status.neq.done)"),
            URLQueryItem(name: "order", value: "updated_at.desc"),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let from { q.append(URLQueryItem(name: "updated_at", value: "gte.\(from)")) }
        let data = try await restSelect(table: "batch_jobs_report", queryItems: q)
        var rows: [BatchJobRow]
        do {
            rows = try JSONDecoder().decode([LossyJobRow].self, from: data).compactMap(\.row)
        } catch {
            throw SupabaseError.invalidResponse("Could not decode background jobs: \(error)")
        }
        let usageIds = rows.filter { $0.kind.hasPerJobUsage && !$0.status.isInFlight }.map(\.jobId)
        if !usageIds.isEmpty, let usage = try? await fetchJobUsage(ids: usageIds) {
            for i in rows.indices where rows[i].kind.hasPerJobUsage {
                rows[i].usage = usage[rows[i].jobId]
            }
        }
        return rows
    }

    /// `llm_usage_report` rows keyed by id (== job id for rewrite/remix/bake-off).
    func fetchJobUsage(ids: [String]) async throws -> [String: BatchJobUsage] {
        struct Row: Decodable {
            let id: String
            let provider: String?
            let model: String?
            let prompt_tokens: Int?
            let completion_tokens: Int?
            let cost_usd_micros: Int64?
            let latency_ms: Int?
        }
        var out: [String: BatchJobUsage] = [:]
        let unique = Array(Set(ids)).sorted()
        for start in stride(from: 0, to: unique.count, by: 100) {
            let slice = unique[start..<min(start + 100, unique.count)]
            let data = try await restSelect(table: "llm_usage_report", queryItems: [
                URLQueryItem(name: "select", value: "id,provider,model,prompt_tokens,completion_tokens,cost_usd_micros,latency_ms"),
                URLQueryItem(name: "id", value: "in.(\(slice.joined(separator: ",")))"),
            ])
            for r in try JSONDecoder().decode([Row].self, from: data) {
                out[r.id] = BatchJobUsage(
                    provider: r.provider, model: r.model,
                    promptTokens: r.prompt_tokens ?? 0, completionTokens: r.completion_tokens ?? 0,
                    costUsdMicros: r.cost_usd_micros ?? 0, latencyMs: r.latency_ms ?? 0
                )
            }
        }
        return out
    }

    /// Cancel a queued/running job. No-op for kinds without a cancel RPC.
    public func cancelJob(kind: BatchJobKind, id: String) async throws {
        guard let rpcName = kind.cancelRPC else { return }
        try await jobRPC(rpcName, ["p_job_id": id])
    }

    /// Re-queue a failed job (server-side reset + best-effort worker kick).
    public func retryJob(kind: BatchJobKind, id: String) async throws {
        guard let rpcName = kind.retryRPC else { return }
        try await jobRPC(rpcName, ["p_job_id": id])
    }

    // MARK: Recipe page helpers

    /// Every import item whose OCR run produced this recipe, in page order
    /// (`listByCreatedRecipeId`). Owner-scoped, so a viewer who didn't import
    /// the recipe gets `[]` — the gate for "View Original Scan".
    public func fetchImportItemsForRecipe(recipeId: String) async throws -> [ImportItem] {
        let uid = try requireUserId()
        let data = try await restSelect(table: "import_items", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "owner_id", value: "eq.\(uid)"),
            URLQueryItem(name: "created_recipe_ids", value: "cs.{\(recipeId)}"),
            URLQueryItem(name: "status", value: "neq.DISCARDED"),
            URLQueryItem(name: "order", value: "page_index.asc,id.asc"),
        ])
        do {
            return try JSONDecoder().decode([ImportItem].self, from: data)
        } catch {
            throw SupabaseError.invalidResponse("Could not decode import items: \(error)")
        }
    }

    /// Enqueue a Gemini cover job for one recipe (`cover_jobs_enqueue('recipe', id)`)
    /// and kick the worker when something was queued (`generateCovers`). The
    /// worker stamps `cover_image_path` server-side; the cover arrives via sync.
    /// Throws `CoverWorkerNotConfiguredError` when the worker isn't set up.
    @discardableResult
    public func generateRecipeCover(recipeId: String) async throws -> Int {
        let body = try JSONSerialization.data(withJSONObject: ["p_scope": "recipe", "p_target_id": recipeId])
        let data = try await rpc("cover_jobs_enqueue", jsonBody: body)
        let queued = Self.decodeCount(data)
        if queued > 0 {
            do {
                _ = try await rpc("cover_kick", jsonBody: Data("{}".utf8))
            } catch {
                let message = Self.jobsErrorMessage(error)
                if message.hasPrefix("COVER_WORKER_NOT_CONFIGURED") {
                    throw CoverWorkerNotConfiguredError(message: message)
                }
                throw JobsActionError(message: message)
            }
        }
        return queued
    }

    /// Delete a recipe cover object + its thumbnail (`removeRecipeCover`).
    public func removeRecipeCoverObject(path: String) async throws {
        try await storageRemove(bucket: "covers", paths: [path, Self.thumbPath(for: path)])
    }

    /// Cancel/retry RPCs return `boolean`: `false` means the job is missing or
    /// no longer eligible (already finished, claimed, or retried elsewhere), so
    /// it surfaces as `JobsActionError.staleJob` instead of a silent success.
    private func jobRPC(_ name: String, _ body: [String: String]) async throws {
        let data: Data
        do {
            data = try await rpc(name, jsonBody: try JSONSerialization.data(withJSONObject: body))
        } catch {
            throw JobsActionError(message: Self.jobsErrorMessage(error))
        }
        if Self.decodeJobRPCResult(data) == false {
            throw JobsActionError.staleJob
        }
    }

    /// The Boolean RPC result, or nil when the body isn't a JSON boolean.
    static func decodeJobRPCResult(_ data: Data) -> Bool? {
        // Compare the literal JSON token: on Linux, `NSNumber` can't
        // distinguish a JSON boolean from 0/1.
        switch String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    /// The PostgREST `message` from an HTTP error body, else the error text.
    static func jobsErrorMessage(_ error: Error) -> String {
        guard case let SupabaseError.httpError(_, body) = error else { return error.localizedDescription }
        let obj = (body.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
        return (obj?["message"] as? String) ?? (obj?["error"] as? String) ?? body
    }

    static func decodeCount(_ data: Data) -> Int {
        if let n = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? Int { return n }
        return Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }
}

public struct JobsActionError: Error, Sendable, LocalizedError, Hashable {
    public enum Kind: String, Sendable, Hashable {
        /// The server rejected the call (HTTP / PostgREST error).
        case failed
        /// The RPC returned `false`: the job is gone or no longer eligible.
        case staleJob
    }

    public let kind: Kind
    public let message: String
    public init(message: String, kind: Kind = .failed) {
        self.message = message
        self.kind = kind
    }
    public var errorDescription: String? { message }
    public var isStaleJob: Bool { kind == .staleJob }

    /// Typed stale-job error for a cancel/retry that changed nothing.
    public static let staleJob = JobsActionError(
        message: "This job has already finished or changed. Refresh to see its current status.",
        kind: .staleJob
    )
}

public struct CoverWorkerNotConfiguredError: Error, Sendable, LocalizedError, Hashable {
    public let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? {
        "Cover generation isn't set up on this server yet. \(message)"
    }
}

/// Skips rows with an unknown kind/status (a future server arm) instead of
/// failing the whole feed.
private struct LossyJobRow: Decodable {
    let row: BatchJobRow?
    init(from decoder: Decoder) throws {
        row = try? BatchJobRow(from: decoder)
    }
}
