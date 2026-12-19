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
    private let logger = Logger(subsystem: "app.cookyourbooks", category: "Diagnostics")

    init() {}

    /// Bumped on every write — cheap change detection for polling UIs.
    var revision: Int { lock.withLock { revisionCounter } }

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

    func logSync(_ level: SyncLogLevel, _ message: String, data: [String: String] = [:]) {
        lock.withLock {
            syncLogBuffer.append(SyncLogEntry(id: takeId(), at: Date(), level: level, message: message, data: data))
            Self.trim(&syncLogBuffer, to: Self.syncLogLimit)
            revisionCounter += 1
        }
        let detail = data.isEmpty ? "" : " " + data.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        switch level {
        case .info: logger.info("sync: \(message, privacy: .public)\(detail, privacy: .public)")
        case .warn: logger.warning("sync: \(message, privacy: .public)\(detail, privacy: .public)")
        case .error: logger.error("sync: \(message, privacy: .public)\(detail, privacy: .public)")
        }
        if level != .info {
            recordConsole(level == .error ? .error : .warn, "[sync] \(message)\(detail)")
        }
    }

    /// Log one completed sync cycle (the native `sync.cycle` span attributes).
    func logSyncCycle(_ report: SyncCycleReport) {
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
        logSync(.info, "cycle complete", data: data)
        if let pushError = report.pushError {
            logSync(.warn, "push failed", data: ["error": Self.truncate(pushError, Self.maxText)])
        }
        for warning in report.warnings {
            logSync(.warn, Self.truncate(warning, Self.maxText))
        }
    }

    // MARK: - Console / errors

    func recordConsole(_ level: ConsoleLevel, _ text: String) {
        let text = Self.truncate(text, Self.maxText)
        lock.withLock {
            consoleBuffer.append(ConsoleEntry(id: takeId(), at: Date(), level: level, text: text))
            Self.trim(&consoleBuffer, to: Self.consoleLimit)
            revisionCounter += 1
        }
    }

    func recordError(_ error: any Error, context: String) {
        if error is CancellationError { return }
        let description = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        recordConsole(.error, "\(context): \(description)")
    }

    // MARK: - Search

    func recordSearch(_ timing: SearchTiming) {
        guard timing.mode != SearchMode.empty else { return }
        lock.withLock {
            lastSearchRecord = SearchRecord(timing: timing, at: Date())
            revisionCounter += 1
        }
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
    var lastSearchJSON: JSONValue? {
        guard let record = lastSearch() else { return nil }
        let t = record.timing
        var stages: [String: JSONValue] = ["literal": .number(Self.round1(t.literalMs))]
        if t.embedMs > 0 { stages["embed"] = .number(Self.round1(t.embedMs)) }
        if t.cosineMs > 0 { stages["cosine"] = .number(Self.round1(t.cosineMs)) }
        if t.metadataMs > 0 { stages["metadata"] = .number(Self.round1(t.metadataMs)) }
        var o: [String: JSONValue] = [
            "q": .string(Self.truncate(t.query, Self.maxLabel)),
            "total": .number(Self.round1(t.totalMs)),
            "stages": .object(stages),
            "mode": .string(t.mode == SearchMode.hybrid ? "semantic" : "substring"),
            "nativeMode": .string(t.mode),
            "vectors": .number(Double(t.vectorsScanned)),
            "hits": .number(Double(t.hitCount)),
            "at": Self.epochMs(record.at),
        ]
        if let reason = t.fallbackReason { o["fallbackReason"] = .string(Self.truncate(reason, Self.maxText)) }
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
