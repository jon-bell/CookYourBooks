import CookYourBooksSearch
import CookYourBooksSync
import Foundation
import OSLog

/// Thread-safe, in-memory evidence buffers attached to feedback reports and shown in
/// the Sync Debug screen. Native port of the web `feedback/breadcrumbs.ts`,
/// `feedback/consoleTail.ts`, `local/syncLog.ts` and `search/perf.ts`; the JSON
/// produced by `*JSON` matches those modules' shapes (epoch-ms `at`, same keys) so the
/// `/admin/feedback` triage view renders native reports exactly like web ones.
///
/// Callable from any isolation domain (sync callbacks, the realtime actor, views).
final class AppDiagnostics: @unchecked Sendable {
    static let shared = AppDiagnostics()

    static let breadcrumbLimit = 100
    static let syncLogLimit = 100
    static let consoleLimit = 50
    /// Labels can be a whole recipe title; enough to identify, not to bloat.
    static let maxLabel = 80
    /// One stack trace is plenty.
    static let maxText = 600

    enum BreadcrumbKind: String, Sendable { case route, click, event }
    enum SyncLogLevel: String, Sendable { case info, warn, error }
    enum ConsoleLevel: String, Sendable { case error, warn }

    struct Breadcrumb: Sendable, Identifiable, Hashable {
        let id: Int
        let at: Date
        let kind: BreadcrumbKind
        let label: String
        let data: [String: String]
    }

    struct SyncLogEntry: Sendable, Identifiable, Hashable {
        let id: Int
        let at: Date
        let level: SyncLogLevel
        let message: String
        let data: [String: String]
    }

    struct ConsoleEntry: Sendable, Identifiable, Hashable {
        let id: Int
        let at: Date
        let level: ConsoleLevel
        let text: String
    }

    struct SearchRecord: Sendable, Hashable {
        let timing: SearchTiming
        let at: Date
    }

    private let lock = NSLock()
    private var nextId = 1
    private var breadcrumbBuffer: [Breadcrumb] = []
    private var syncLogBuffer: [SyncLogEntry] = []
    private var consoleBuffer: [ConsoleEntry] = []
    private var lastSearchRecord: SearchRecord?
    private var revisionCounter = 0
    private var generationCounter = 0
    private let logger = Logger(subsystem: "app.cookyourbooks", category: "Diagnostics")

    init() {}

    /// Bumped on every write — cheap change detection for polling UIs.
    var revision: Int { lock.withLock { revisionCounter } }

    /// Bumped by `clear()` (an account/workspace teardown). Callbacks that outlive their
    /// session capture it up front and pass it back as `generation:`, so a late write
    /// from a retired session is dropped instead of leaking into the next account's logs.
    var sessionGeneration: Int { lock.withLock { generationCounter } }

    // MARK: - Breadcrumbs

    func trackRoute(_ path: String) {
        addBreadcrumb(.route, label: path, data: [:])
    }

    func trackTap(_ label: String, data: [String: String] = [:]) {
        addBreadcrumb(.click, label: label, data: data)
    }

    /// Things neither navigation nor taps can see (a search that ran, a sync failure).
    func track(_ name: String, data: [String: String] = [:]) {
        addBreadcrumb(.event, label: name, data: data)
    }

    private func addBreadcrumb(_ kind: BreadcrumbKind, label: String, data: [String: String]) {
        let label = Self.truncate(label, Self.maxLabel)
        lock.withLock {
            breadcrumbBuffer.append(Breadcrumb(id: takeId(), at: Date(), kind: kind, label: label, data: data))
            Self.trim(&breadcrumbBuffer, to: Self.breadcrumbLimit)
            revisionCounter += 1
        }
        SentryTelemetry.addBreadcrumb(category: kind.rawValue, message: label, data: data)
    }

    // MARK: - Sync log

    func logSync(_ level: SyncLogLevel, _ message: String, data: [String: String] = [:], generation: Int? = nil) {
        // Warnings/errors carry server error text: strip response bodies before storing.
        let message = level == .info ? message : Self.sanitizeErrorMessage(message)
        let data = level == .info ? data : data.mapValues(Self.sanitizeErrorMessage)
        let accepted: Bool = lock.withLock {
            if let generation, generation != generationCounter { return false }
            syncLogBuffer.append(SyncLogEntry(id: takeId(), at: Date(), level: level, message: message, data: data))
            Self.trim(&syncLogBuffer, to: Self.syncLogLimit)
            revisionCounter += 1
            return true
        }
        guard accepted else { return }
        let detail = data.isEmpty ? "" : " " + data.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        switch level {
        case .info: logger.info("sync: \(message, privacy: .public)\(detail, privacy: .public)")
        case .warn: logger.warning("sync: \(message, privacy: .public)\(detail, privacy: .public)")
        case .error: logger.error("sync: \(message, privacy: .public)\(detail, privacy: .public)")
        }
        if level != .info {
            recordConsole(level == .error ? .error : .warn, "[sync] \(message)\(detail)", generation: generation)
        }
    }

    /// Log one completed sync cycle (the native `sync.cycle` span attributes).
    func logSyncCycle(_ report: SyncCycleReport, generation: Int? = nil) {
        var data: [String: String] = [
            "durationMs": String(Int(report.durationMs.rounded())),
            "collections": String(report.collectionsPulled),
            "recipes": String(report.recipesPulled),
            "bodies": String(report.bodiesPulled),
            "aux": String(report.auxiliaryRowsPulled),
            "removed": String(report.rowsRemoved),
            "pushed": String(report.outboxPushed),
            "snapshot": String(report.usedSnapshot),
        ]
        if let t = report.transfer {
            data["bytesPulled"] = String(t.totalDown)
            data["bytesPushed"] = String(t.totalUp)
            data["requests"] = String(t.totalRequests)
        }
        if let cycleId = report.cycleId { data["cycleId"] = cycleId }
        logSync(.info, "cycle complete", data: data, generation: generation)
        if let pushError = report.pushError {
            logSync(.warn, "push failed", data: ["error": pushError], generation: generation)
        }
        for warning in report.warnings {
            logSync(.warn, warning, generation: generation)
        }
    }

    // MARK: - Console / errors

    func recordConsole(_ level: ConsoleLevel, _ text: String, generation: Int? = nil) {
        let text = Self.sanitizeErrorMessage(text)
        lock.withLock {
            if let generation, generation != generationCounter { return }
            consoleBuffer.append(ConsoleEntry(id: takeId(), at: Date(), level: level, text: text))
            Self.trim(&consoleBuffer, to: Self.consoleLimit)
            revisionCounter += 1
        }
    }

    func recordError(_ error: any Error, context: String, generation: Int? = nil) {
        if error is CancellationError { return }
        recordConsole(.error, "\(context): \(Self.sanitizeError(error))", generation: generation)
    }

    // MARK: - Error sanitizing

    /// A diagnostics-safe description of `error`: for Supabase HTTP failures only the
    /// status, a coarse category and a recognized error code survive — never the raw
    /// PostgREST/GoTrue response body, which can echo rejected row values.
    static func sanitizeError(_ error: any Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let e = error as? SupabaseError {
            switch e {
            case .httpError(let code, let body): return httpSummary(status: code, body: body)
            case .unauthenticated: return "not signed in"
            case .invalidResponse: return "invalid server response"
            }
        }
        if let e = error as? URLError { return "network error (\(e.code.rawValue))" }
        let description = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return sanitizeErrorMessage(description)
    }

    /// String form of `sanitizeError` for errors that were already flattened to text
    /// (outbox / watermark `lastError`, `pushError`, sync warnings). Any embedded
    /// `Supabase HTTP <code>: <body>` is reduced to its summary; any other JSON body is cut.
    static func sanitizeErrorMessage(_ raw: String) -> String {
        let ns = raw as NSString
        if let m = httpPattern.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)),
           let status = Int(ns.substring(with: m.range(at: 1))) {
            let prefix = ns.substring(to: m.range.location)
            let body = ns.substring(from: m.range.location + m.range.length)
            return truncate(prefix + httpSummary(status: status, body: body), maxText)
        }
        if raw.hasPrefix("Invalid Supabase response") { return "invalid server response" }
        var text = raw
        if let brace = text.firstIndex(where: { $0 == "{" || $0 == "[" }) {
            text = String(text[..<brace]).trimmingCharacters(in: .whitespaces) + " …"
        }
        return truncate(text, maxText)
    }

    nonisolated(unsafe) private static let httpPattern = try! NSRegularExpression(pattern: #"Supabase HTTP (\d{3}):?"#)
    nonisolated(unsafe) private static let codePatterns: [NSRegularExpression] = [
        // PostgREST / Postgres: {"code":"23505", …} or {"code":"PGRST116", …}
        try! NSRegularExpression(pattern: #""code"\s*:\s*"([A-Za-z0-9_]{1,40})""#),
        // GoTrue: {"error":"invalid_grant"} / {"error_code":"session_expired"}
        try! NSRegularExpression(pattern: #""error_code"\s*:\s*"([A-Za-z0-9_]{1,40})""#),
        try! NSRegularExpression(pattern: #""error"\s*:\s*"([a-z][a-z0-9_]{1,40})""#),
        // RPC-raised prefixes: TOS_NOT_ACCEPTED: / OCR_WORKER_NOT_CONFIGURED: / REVIEW_CHANGED
        try! NSRegularExpression(pattern: #"\b([A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+)\b"#),
    ]

    private static func httpSummary(status: Int, body: String) -> String {
        let category = switch status {
        case 400: "bad request"
        case 401: "unauthorized"
        case 403: "forbidden"
        case 404: "not found"
        case 409: "conflict"
        case 413: "payload too large"
        case 422: "unprocessable"
        case 429: "rate limited"
        case 500...599: "server error"
        default: "error"
        }
        var out = "HTTP \(status) \(category)"
        if let code = recognizedCode(in: body) { out += " (\(code))" }
        return out
    }

    private static func recognizedCode(in body: String) -> String? {
        let range = NSRange(location: 0, length: (body as NSString).length)
        func first(_ patterns: ArraySlice<NSRegularExpression>) -> String? {
            for pattern in patterns {
                if let m = pattern.firstMatch(in: body, range: range), m.numberOfRanges > 1 {
                    return (body as NSString).substring(with: m.range(at: 1))
                }
            }
            return nil
        }
        let code = first(codePatterns.dropLast())
        // A generic `raise exception` (P0001) is better identified by its message prefix.
        if code == nil || code == "P0001", let prefix = first(codePatterns.suffix(1)) { return prefix }
        return code
    }

    // MARK: - Search

    func recordSearch(_ timing: SearchTiming, generation: Int? = nil) {
        guard timing.mode != SearchMode.empty else { return }
        let accepted: Bool = lock.withLock {
            if let generation, generation != generationCounter { return false }
            lastSearchRecord = SearchRecord(timing: timing, at: Date())
            revisionCounter += 1
            return true
        }
        guard accepted else { return }
        track("search", data: [
            "mode": timing.mode,
            "hits": String(timing.hitCount),
            "ms": String(Int(timing.totalMs.rounded())),
        ])
    }

    // MARK: - Snapshots

    func breadcrumbs() -> [Breadcrumb] { lock.withLock { breadcrumbBuffer } }
    func syncLog() -> [SyncLogEntry] { lock.withLock { syncLogBuffer } }
    func consoleTail() -> [ConsoleEntry] { lock.withLock { consoleBuffer } }
    func lastSearch() -> SearchRecord? { lock.withLock { lastSearchRecord } }

    func clear() {
        lock.withLock {
            breadcrumbBuffer = []
            syncLogBuffer = []
            consoleBuffer = []
            lastSearchRecord = nil
            revisionCounter += 1
            generationCounter += 1
        }
    }

    // MARK: - JSON (web payload shapes)

    var breadcrumbsJSON: JSONValue {
        .array(breadcrumbs().map { b in
            var o: [String: JSONValue] = [
                "id": .number(Double(b.id)),
                "at": Self.epochMs(b.at),
                "kind": .string(b.kind.rawValue),
                "label": .string(b.label),
            ]
            if !b.data.isEmpty { o["data"] = Self.object(b.data) }
            return .object(o)
        })
    }

    var syncLogJSON: JSONValue {
        .array(syncLog().map { e in
            var o: [String: JSONValue] = [
                "id": .number(Double(e.id)),
                "at": Self.epochMs(e.at),
                "level": .string(e.level.rawValue),
                "message": .string(e.message),
            ]
            if !e.data.isEmpty { o["data"] = Self.object(e.data) }
            return .object(o)
        })
    }

    var consoleTailJSON: JSONValue {
        .array(consoleTail().map { e in
            .object([
                "at": Self.epochMs(e.at),
                "level": .string(e.level.rawValue),
                "text": .string(e.text),
            ])
        })
    }

    /// `SearchTimings` from `apps/web/src/search/perf.ts`, or nil before any search ran.
    /// Deliberately an allowlist of timing/shape fields: the query text itself (`q` on
    /// the web) is never exported — it's personal and the attachment is labelled as timings.
    var lastSearchJSON: JSONValue? {
        guard let record = lastSearch() else { return nil }
        let t = record.timing
        var stages: [String: JSONValue] = ["literal": .number(Self.round1(t.literalMs))]
        if t.embedMs > 0 { stages["embed"] = .number(Self.round1(t.embedMs)) }
        if t.cosineMs > 0 { stages["cosine"] = .number(Self.round1(t.cosineMs)) }
        if t.metadataMs > 0 { stages["metadata"] = .number(Self.round1(t.metadataMs)) }
        var o: [String: JSONValue] = [
            "total": .number(Self.round1(t.totalMs)),
            "stages": .object(stages),
            "mode": .string(t.mode == SearchMode.hybrid ? "semantic" : "substring"),
            "nativeMode": .string(t.mode),
            "vectors": .number(Double(t.vectorsScanned)),
            "hits": .number(Double(t.hitCount)),
            "at": Self.epochMs(record.at),
        ]
        if let reason = t.fallbackReason { o["fallbackReason"] = .string(Self.sanitizeErrorMessage(reason)) }
        return .object(o)
    }

    // MARK: - Helpers

    private func takeId() -> Int {
        defer { nextId += 1 }
        return nextId
    }

    private static func trim<T>(_ buffer: inout [T], to limit: Int) {
        if buffer.count > limit { buffer.removeFirst(buffer.count - limit) }
    }

    static func truncate(_ s: String, _ max: Int) -> String {
        s.count > max ? String(s.prefix(max - 1)) + "…" : s
    }

    private static func epochMs(_ d: Date) -> JSONValue {
        .number((d.timeIntervalSince1970 * 1000).rounded())
    }

    private static func round1(_ v: Double) -> Double {
        (v * 10).rounded() / 10
    }

    private static func object(_ d: [String: String]) -> JSONValue {
        .object(d.mapValues { .string($0) })
    }
}
