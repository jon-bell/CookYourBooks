import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Per-phase transfer totals for one metered sync cycle.
public struct PhaseTransfer: Sendable, Hashable {
    public var bytesDown: Int = 0
    public var bytesUp: Int = 0
    public var requests: Int = 0
    public var rows: Int = 0
    public var durationMs: Double = 0

    public init(bytesDown: Int = 0, bytesUp: Int = 0, requests: Int = 0, rows: Int = 0, durationMs: Double = 0) {
        self.bytesDown = bytesDown
        self.bytesUp = bytesUp
        self.requests = requests
        self.rows = rows
        self.durationMs = durationMs
    }
}

public struct TransferMeterSnapshot: Sendable, Hashable {
    public let phases: [String: PhaseTransfer]
    public var totalDown: Int { phases.values.reduce(0) { $0 + $1.bytesDown } }
    public var totalUp: Int { phases.values.reduce(0) { $0 + $1.bytesUp } }
    public var totalRequests: Int { phases.values.reduce(0) { $0 + $1.requests } }

    public init(phases: [String: PhaseTransfer]) {
        self.phases = phases
    }

    /// One `record_sync_transfer` event per phase that made at least one request, in the
    /// exact shape the RPC reads (`direction`, `phase`, `rows`, `bytes`, `duration_ms`,
    /// `requests` — see `20260704000000_data_transfer_metrics.sql`). Mirrors the web
    /// `recordTransfer` in `SyncProvider.tsx`: the `push` phase is a push row carrying the
    /// uploaded bytes; every other phase is a pull row carrying the downloaded bytes.
    public func recordSyncTransferEvents() -> [[String: Any]] {
        phases
            .filter { $0.value.requests > 0 }
            .sorted { $0.key < $1.key }
            .map { name, p in
                let isPush = name == TransferMeter.Phase.push
                return [
                    "direction": isPush ? "push" : "pull",
                    "phase": name,
                    "rows": p.rows,
                    "bytes": isPush ? p.bytesUp : p.bytesDown,
                    "duration_ms": Int(p.durationMs.rounded()),
                    "requests": p.requests,
                ]
            }
    }
}

/// Thread-safe per-cycle data-transfer meter (Swift port of `apps/web/src/local/transferMeter.ts`).
///
/// A single measurement window that the sync engine opens at the top of a cycle and
/// closes at the end. `MeteredHTTPTransport` reports every request while a window is
/// open (a no-op otherwise, so non-cycle traffic — and the metrics flush itself — cost
/// nothing). Requests are attributed to whatever phase was last set via `setPhase`.
public final class TransferMeter: @unchecked Sendable {
    /// Phase labels shared with the web client so `/data-usage` groups both alike.
    public enum Phase {
        public static let other = "other"
        public static let push = "push"
        public static let snapshotMeta = "snapshot_meta"
        public static let snapshotBodies = "snapshot_bodies"
        public static let collections = "collections"
        public static let recipes = "recipes"
        public static let tail = "tail"
        public static let householdSnapshot = "household_snapshot"
        public static let household = "household"
        public static let reconcile = "reconcile"
    }

    private let lock = NSLock()
    private var active = false
    private var currentPhase = Phase.other
    private var phaseStartedAt: ContinuousClock.Instant?
    private var phases: [String: PhaseTransfer] = [:]

    public init() {}

    public var isMetering: Bool { lock.withLock { active } }

    /// Open a fresh window (discarding anything from the previous one).
    public func beginWindow() {
        lock.withLock {
            active = true
            currentPhase = Phase.other
            phaseStartedAt = .now
            phases = [:]
        }
    }

    /// Close the window and return what it measured.
    @discardableResult
    public func endWindow() -> TransferMeterSnapshot {
        lock.withLock {
            closeCurrentPhaseLocked()
            active = false
            return TransferMeterSnapshot(phases: phases)
        }
    }

    /// Tag subsequent requests with `name` until the next call.
    public func setPhase(_ name: String) {
        lock.withLock {
            guard active, name != currentPhase else { return }
            closeCurrentPhaseLocked()
            currentPhase = name
            phaseStartedAt = .now
        }
    }

    /// Called by `MeteredHTTPTransport` for every completed request.
    public func recordTransfer(bytesDown: Int, bytesUp: Int) {
        lock.withLock {
            guard active else { return }
            phases[currentPhase, default: PhaseTransfer()].bytesDown += max(0, bytesDown)
            phases[currentPhase, default: PhaseTransfer()].bytesUp += max(0, bytesUp)
            phases[currentPhase, default: PhaseTransfer()].requests += 1
        }
    }

    /// Attribute a row count to the current phase (bytes don't tell us rows).
    public func addRows(_ rows: Int) {
        guard rows > 0 else { return }
        lock.withLock {
            guard active else { return }
            phases[currentPhase, default: PhaseTransfer()].rows += rows
        }
    }

    public func snapshot() -> TransferMeterSnapshot {
        lock.withLock { TransferMeterSnapshot(phases: phases) }
    }

    private func closeCurrentPhaseLocked() {
        guard active, let started = phaseStartedAt else { return }
        let d = started.duration(to: .now)
        let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        // Only phases that did network work get a duration.
        if phases[currentPhase] != nil {
            phases[currentPhase, default: PhaseTransfer()].durationMs += ms
        }
        phaseStartedAt = nil
    }
}

/// `HTTPTransport` decorator that reports request/response sizes to a `TransferMeter`.
///
/// Down-bytes prefer the response `Content-Length` (the on-the-wire size, already
/// gzip-compressed when the gateway gzips — what the web client reports) and fall back
/// to the decoded body length. Up-bytes are the request body length. Failed requests
/// (thrown by the inner transport) count as a request with zero down-bytes.
public struct MeteredHTTPTransport: HTTPTransport {
    public let inner: any HTTPTransport
    public let meter: TransferMeter

    public init(wrapping inner: any HTTPTransport, meter: TransferMeter) {
        self.inner = inner
        self.meter = meter
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let up = request.body?.count ?? 0
        let response: HTTPResponse
        do {
            response = try await inner.send(request)
        } catch {
            meter.recordTransfer(bytesDown: 0, bytesUp: up)
            throw error
        }
        meter.recordTransfer(bytesDown: Self.downBytes(response, method: request.method), bytesUp: up)
        return response
    }

    static func downBytes(_ response: HTTPResponse, method: String = "GET") -> Int {
        // A HEAD response's Content-Length describes the body it did NOT send.
        if method.uppercased() == "HEAD" { return response.body.count }
        if let raw = response.headers.first(where: { $0.key.lowercased() == "content-length" })?.value,
           let n = Int(raw.trimmingCharacters(in: .whitespaces)), n >= 0 {
            return n
        }
        return response.body.count
    }
}
