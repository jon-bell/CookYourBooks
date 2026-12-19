import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Lightweight Supabase Realtime (Phoenix channels, JSON serializer vsn 1.0.0) client
// subscribing to `postgres_changes` — the native counterpart of `subscribeRealtime` in
// `apps/web/src/local/sync.ts`. It never applies payloads itself: every change is a
// *signal* (debounced and coalesced) that the host turns into one incremental
// `SyncEngine.syncNow()`, so the keyset pull stays the single write path.
//
// Split for testability: `RealtimeProtocol` (pure message building/parsing) and the
// `RealtimeSubscriber` actor (join, heartbeat, exponential-backoff reconnect, debounce)
// compile everywhere; only the `URLSessionWebSocketTask` adapter is Apple-only.

// MARK: - Bindings

/// One `postgres_changes` binding in the channel join config.
public struct RealtimeBinding: Sendable, Hashable {
    public let event: String
    public let schema: String
    public let table: String
    public let filter: String?

    public init(event: String = "*", schema: String = "public", table: String, filter: String? = nil) {
        self.event = event
        self.schema = schema
        self.table = table
        self.filter = filter
    }

    var jsonObject: [String: Any] {
        var o: [String: Any] = ["event": event, "schema": schema, "table": table]
        if let filter { o["filter"] = filter }
        return o
    }

    /// The bindings the web client registers that matter to the native sync engine.
    ///
    /// Own rows are filtered by `owner_id` so a public recipe edited by someone else
    /// doesn't wake every client. Recipe DELETE is unfiltered: under default replica
    /// identity a DELETE payload only carries the PK, so an `owner_id` filter would drop
    /// it. Household bindings (only with a sharing household claim) watch co-members'
    /// rows — RLS delivers only what the viewer can read.
    public static func syncBindings(ownerId: String, householdId: String?) -> [RealtimeBinding] {
        let own = "owner_id=eq.\(ownerId)"
        var out: [RealtimeBinding] = [
            RealtimeBinding(table: "recipe_collections", filter: own),
            RealtimeBinding(event: "INSERT", table: "recipes", filter: own),
            RealtimeBinding(event: "UPDATE", table: "recipes", filter: own),
            RealtimeBinding(event: "DELETE", table: "recipes"),
            RealtimeBinding(table: "collection_notes", filter: own),
            RealtimeBinding(table: "cooking_events", filter: own),
            RealtimeBinding(table: "multicook_sessions", filter: own),
            RealtimeBinding(table: "multicook_plan_jobs", filter: own),
            RealtimeBinding(table: "recipe_tags", filter: own),
            RealtimeBinding(table: "conversion_rules", filter: own),
            RealtimeBinding(table: "recipe_embeddings", filter: own),
        ]
        if let householdId, !householdId.isEmpty {
            let others = "owner_id=neq.\(ownerId)"
            out += [
                RealtimeBinding(table: "recipe_collections", filter: others),
                RealtimeBinding(table: "recipes", filter: "household_id=eq.\(householdId)"),
                // Co-members' vectors pull into the local mirror (`SyncEngine`'s household
                // embeddings topic); the column + claim read policy come from
                // `20260624000000_recipe_embeddings_household.sql`.
                RealtimeBinding(table: "recipe_embeddings", filter: "household_id=eq.\(householdId)"),
                RealtimeBinding(table: "household_members", filter: "household_id=eq.\(householdId)"),
                RealtimeBinding(table: "cooking_events", filter: others),
                RealtimeBinding(table: "multicook_sessions", filter: others),
                RealtimeBinding(table: "recipe_tags", filter: others),
                RealtimeBinding(table: "collection_notes", filter: others),
            ]
        }
        return out
    }
}

// MARK: - Changes

/// A single `postgres_changes` event, reduced to what the host needs to decide how to sync.
public struct RealtimeChange: Sendable, Hashable {
    public let table: String
    /// `INSERT` | `UPDATE` | `DELETE`.
    public let type: String
    public let recordId: String?
    public let oldRecordId: String?

    public init(table: String, type: String, recordId: String? = nil, oldRecordId: String? = nil) {
        self.table = table
        self.type = type
        self.recordId = recordId
        self.oldRecordId = oldRecordId
    }
}

/// Changes coalesced over one debounce window.
public struct RealtimeChangeBatch: Sendable, Hashable {
    public let changes: [RealtimeChange]
    /// True when the channel re-subscribed after a drop: events may have been missed,
    /// so the host should run a sync even though `changes` may be empty.
    public let resubscribed: Bool
    /// True when individual events were dropped (the bounded buffer overflowed), so
    /// `deletedRecipeIds` may be incomplete: the host must run a full delete
    /// reconciliation instead of trusting the id list.
    public let forceReconcile: Bool
    /// Tracked independently of `changes` so a membership signal survives overflow.
    private let membershipSignal: Bool

    public init(
        changes: [RealtimeChange],
        resubscribed: Bool = false,
        forceReconcile: Bool = false,
        householdMembershipChanged: Bool = false
    ) {
        self.changes = changes
        self.resubscribed = resubscribed
        self.forceReconcile = forceReconcile
        self.membershipSignal = householdMembershipChanged
    }

    public var tables: Set<String> { Set(changes.map(\.table)) }

    /// Household membership / sharing changed: reset household watermarks for a full re-pull.
    public var householdMembershipChanged: Bool {
        membershipSignal || changes.contains { $0.table == "household_members" }
    }

    /// Recipe ids deleted server-side (keyset pulls never observe deletes).
    public var deletedRecipeIds: [String] {
        changes.compactMap { $0.table == "recipes" && $0.type == "DELETE" ? $0.oldRecordId : nil }
    }
}

// MARK: - Protocol

public enum RealtimeInbound: Sendable, Equatable {
    case reply(ref: String?, ok: Bool, reason: String?)
    case change(RealtimeChange)
    case system(ok: Bool, message: String?)
    case channelError(String?)
    case channelClosed
    case ignored
}

public enum RealtimeProtocol {
    public static let vsn = "1.0.0"
    public static let phoenixTopic = "phoenix"

    /// `wss://<project>/realtime/v1/websocket?apikey=<anon>&vsn=1.0.0` (ws for http).
    public static func socketURL(config: SupabaseConfig) -> URL {
        var comps = URLComponents(
            url: config.url.appending(path: "realtime/v1/websocket", directoryHint: .notDirectory),
            resolvingAgainstBaseURL: false
        )!
        comps.scheme = comps.scheme?.lowercased() == "http" ? "ws" : "wss"
        comps.queryItems = [
            URLQueryItem(name: "apikey", value: config.anonKey),
            URLQueryItem(name: "vsn", value: vsn),
        ]
        return comps.url!
    }

    public static func channelTopic(ownerId: String) -> String { "realtime:cyb:\(ownerId)" }

    public static func joinMessage(topic: String, bindings: [RealtimeBinding], accessToken: String, ref: String) -> String {
        encode([
            "topic": topic,
            "event": "phx_join",
            "ref": ref,
            "join_ref": ref,
            "payload": [
                "config": [
                    "broadcast": ["ack": false, "self": false],
                    "presence": ["key": "", "enabled": false],
                    "postgres_changes": bindings.map(\.jsonObject),
                    "private": false,
                ] as [String: Any],
                "access_token": accessToken,
            ] as [String: Any],
        ])
    }

    public static func heartbeatMessage(ref: String) -> String {
        encode(["topic": phoenixTopic, "event": "heartbeat", "ref": ref, "payload": [String: Any]()])
    }

    public static func accessTokenMessage(topic: String, accessToken: String, ref: String, joinRef: String?) -> String {
        var o: [String: Any] = ["topic": topic, "event": "access_token", "ref": ref, "payload": ["access_token": accessToken]]
        if let joinRef { o["join_ref"] = joinRef }
        return encode(o)
    }

    public static func leaveMessage(topic: String, ref: String, joinRef: String?) -> String {
        var o: [String: Any] = ["topic": topic, "event": "phx_leave", "ref": ref, "payload": [String: Any]()]
        if let joinRef { o["join_ref"] = joinRef }
        return encode(o)
    }

    public static func parse(_ text: String) -> RealtimeInbound? {
        guard let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = obj["event"] as? String
        else { return nil }
        let payload = obj["payload"] as? [String: Any] ?? [:]
        let ref = obj["ref"] as? String
        switch event {
        case "phx_reply":
            let ok = (payload["status"] as? String) == "ok"
            let response = payload["response"] as? [String: Any]
            let reason = (response?["reason"] as? String) ?? (response?["message"] as? String)
            return .reply(ref: ref, ok: ok, reason: reason)
        case "postgres_changes":
            guard let d = payload["data"] as? [String: Any],
                  let table = d["table"] as? String,
                  let type = (d["type"] as? String) ?? (d["eventType"] as? String)
            else { return .ignored }
            let record = d["record"] as? [String: Any]
            let old = d["old_record"] as? [String: Any]
            return .change(RealtimeChange(
                table: table, type: type.uppercased(),
                recordId: record?["id"] as? String, oldRecordId: old?["id"] as? String
            ))
        case "system":
            let ok = (payload["status"] as? String).map { $0 == "ok" } ?? true
            return .system(ok: ok, message: payload["message"] as? String)
        case "phx_error":
            return .channelError(payload["reason"] as? String)
        case "phx_close":
            return .channelClosed
        default:
            return .ignored
        }
    }

    /// Exponential backoff: 1s, 2s, 4s, 8s, 16s, then capped at `cap` (30s default),
    /// with up to 20% jitter subtracted so a fleet of clients doesn't reconnect in lockstep.
    public static func backoffDelay(attempt: Int, cap: Double = 30, jitter: Double = 0) -> Duration {
        let n = max(1, attempt)
        let base = min(cap, pow(2.0, Double(min(n - 1, 16))))
        let j = min(max(jitter, 0), 1) * 0.2 * base
        return .milliseconds(Int64(((base - j) * 1000).rounded()))
    }

    private static func encode(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Socket abstraction

public protocol RealtimeSocket: AnyObject, Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

public enum RealtimeError: Error, Sendable, LocalizedError, Equatable {
    case unsupportedPlatform
    case joinRejected(String?)
    case channelClosed(String?)
    case heartbeatTimeout

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform: "Realtime is not supported on this platform"
        case .joinRejected(let r): "Realtime join rejected\(r.map { ": \($0)" } ?? "")"
        case .channelClosed(let r): "Realtime channel closed\(r.map { ": \($0)" } ?? "")"
        case .heartbeatTimeout: "Realtime heartbeat timed out"
        }
    }
}

#if !os(Linux)
/// `URLSessionWebSocketTask` adapter (Apple platforms).
public final class URLSessionRealtimeSocket: RealtimeSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    public init(url: URL, session: URLSession = .shared) {
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 4 * 1024 * 1024
        task.resume()
    }

    public func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    public func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let s): return s
        case .data(let d): return String(decoding: d, as: UTF8.self)
        @unknown default: return ""
        }
    }

    public func close() {
        task.cancel(with: .goingAway, reason: nil)
    }
}
#endif

// MARK: - Subscriber

public actor RealtimeSubscriber {
    public enum State: Sendable, Equatable {
        case idle
        case connecting
        case subscribed
        case reconnecting(attempt: Int, delaySeconds: Double)
        case stopped
    }

    public typealias SocketFactory = @Sendable (URL) -> any RealtimeSocket

    public static let defaultHeartbeat: Duration = .seconds(25)
    public static let defaultDebounce: Duration = .milliseconds(1500)
    static let maxPendingChanges = 500

    public static var defaultSocketFactory: SocketFactory? {
        #if !os(Linux)
        return { URLSessionRealtimeSocket(url: $0) }
        #else
        return nil
        #endif
    }

    public nonisolated let topic: String
    public nonisolated let bindings: [RealtimeBinding]
    private let url: URL
    private let tokenProvider: @Sendable () async throws -> String
    private let onChanges: @Sendable (RealtimeChangeBatch) async -> Void
    private let onStateChange: (@Sendable (State) -> Void)?
    private let socketFactory: SocketFactory?
    private let heartbeatInterval: Duration
    private let debounce: Duration
    private let backoff: @Sendable (Int) -> Duration

    public private(set) var state: State = .idle
    private var running = false
    private var connectionTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var socket: (any RealtimeSocket)?
    private var refCounter = 0
    private var joinRef: String?
    private var pendingHeartbeatRef: String?
    private var hasSubscribedBefore = false
    private var pending: [RealtimeChange] = []
    private var pendingResync = false
    /// Sticky signals kept outside the bounded `pending` buffer so overflow can never
    /// drop a membership change or a recipe DELETE's need for reconciliation.
    private var pendingHouseholdMembershipChanged = false
    private var pendingForceReconcile = false
    private var lastError: String?

    public init(
        config: SupabaseConfig,
        ownerId: String,
        householdId: String?,
        heartbeat: Duration = RealtimeSubscriber.defaultHeartbeat,
        debounce: Duration = RealtimeSubscriber.defaultDebounce,
        socketFactory: SocketFactory? = RealtimeSubscriber.defaultSocketFactory,
        backoff: @escaping @Sendable (Int) -> Duration = { RealtimeProtocol.backoffDelay(attempt: $0, jitter: Double.random(in: 0...1)) },
        tokenProvider: @escaping @Sendable () async throws -> String,
        onStateChange: (@Sendable (State) -> Void)? = nil,
        onChanges: @escaping @Sendable (RealtimeChangeBatch) async -> Void
    ) {
        self.topic = RealtimeProtocol.channelTopic(ownerId: ownerId)
        self.bindings = RealtimeBinding.syncBindings(ownerId: ownerId, householdId: householdId)
        self.url = RealtimeProtocol.socketURL(config: config)
        self.heartbeatInterval = heartbeat
        self.debounce = debounce
        self.socketFactory = socketFactory
        self.backoff = backoff
        self.tokenProvider = tokenProvider
        self.onStateChange = onStateChange
        self.onChanges = onChanges
    }

    public var lastFailure: String? { lastError }

    public func start() {
        guard !running else { return }
        guard socketFactory != nil else {
            lastError = RealtimeError.unsupportedPlatform.localizedDescription
            setState(.stopped)
            return
        }
        running = true
        // Weakly held between socket lifetimes (and across the backoff sleep), so the
        // long-lived loop never pins the subscriber; `stop()` closes the socket, which
        // unblocks the one await (`receive()`) that does hold it.
        connectionTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let next = await self?.connectCycle(previousAttempt: attempt) else { return }
                attempt = next.attempt
                do { try await Task.sleep(for: next.delay) } catch { return }
            }
        }
    }

    public func stop() {
        guard running || state != .stopped else { return }
        running = false
        connectionTask?.cancel()
        connectionTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        flushTask?.cancel()
        flushTask = nil
        pending = []
        pendingResync = false
        pendingHouseholdMembershipChanged = false
        pendingForceReconcile = false
        // Close synchronously: this unblocks a pending `receive()`/`send()` right away
        // (an awaited graceful `phx_leave` could stall indefinitely on a dead socket).
        // Phoenix tears down every channel on the socket when it closes, so no leave
        // frame is needed.
        let s = socket
        socket = nil
        s?.close()
        setState(.stopped)
    }

    /// Push a refreshed JWT to the joined channel so RLS-filtered delivery continues
    /// past the old token's expiry (Realtime closes the channel on an expired token).
    public func updateAccessToken(_ token: String) async {
        guard state == .subscribed, let socket, !token.isEmpty else { return }
        let msg = RealtimeProtocol.accessTokenMessage(topic: topic, accessToken: token, ref: nextRef(), joinRef: joinRef)
        try? await socket.send(msg)
    }

    // MARK: Connection loop

    /// One connect attempt; returns the next backoff, or nil when the loop should end.
    private func connectCycle(previousAttempt: Int) async -> (attempt: Int, delay: Duration)? {
        guard running, !Task.isCancelled else { return nil }
        setState(.connecting)
        let subscribed = await connectOnce()
        guard running, !Task.isCancelled else { return nil }
        let attempt = subscribed ? 1 : previousAttempt + 1
        let delay = backoff(attempt)
        setState(.reconnecting(attempt: attempt, delaySeconds: Self.seconds(delay)))
        return (attempt, delay)
    }

    /// After any suspension on `s`, a `stop()`/`start()` may have retired it: only the
    /// live socket of a running, uncancelled loop may touch shared state.
    private func isCurrent(_ s: any RealtimeSocket) -> Bool {
        running && !Task.isCancelled && socket === s
    }

    /// One socket lifetime. Returns whether the channel ever subscribed (resets backoff).
    private func connectOnce() async -> Bool {
        guard let socketFactory else { return false }
        let token: String
        do {
            token = try await tokenProvider()
        } catch {
            if running, !Task.isCancelled { lastError = "token: \(error.localizedDescription)" }
            return false
        }
        guard running, !Task.isCancelled else { return false }

        let s = socketFactory(url)
        socket = s
        pendingHeartbeatRef = nil
        var subscribed = false
        defer {
            s.close()
            if socket === s {
                socket = nil
                heartbeatTask?.cancel()
                heartbeatTask = nil
            }
        }
        do {
            let ref = nextRef()
            joinRef = ref
            try await s.send(RealtimeProtocol.joinMessage(topic: topic, bindings: bindings, accessToken: token, ref: ref))
            guard isCurrent(s) else { return subscribed }
            startHeartbeat(s)
            while isCurrent(s) {
                let text = try await s.receive()
                guard isCurrent(s) else { return subscribed }
                guard let message = RealtimeProtocol.parse(text) else { continue }
                switch message {
                case .reply(let r, let ok, let reason):
                    if r != nil, r == joinRef {
                        guard ok else { throw RealtimeError.joinRejected(reason) }
                        if !subscribed {
                            subscribed = true
                            lastError = nil
                            setState(.subscribed)
                            if hasSubscribedBefore { enqueueResync() }
                            hasSubscribedBefore = true
                        }
                    } else if r != nil, r == pendingHeartbeatRef {
                        pendingHeartbeatRef = nil
                    }
                case .change(let change):
                    enqueue(change)
                case .system(let ok, let msg):
                    if !ok { throw RealtimeError.channelClosed(msg) }
                case .channelError(let reason):
                    throw RealtimeError.channelClosed(reason)
                case .channelClosed:
                    throw RealtimeError.channelClosed(nil)
                case .ignored:
                    break
                }
            }
        } catch {
            if !(error is CancellationError), isCurrent(s) { lastError = error.localizedDescription }
        }
        return subscribed
    }

    private func startHeartbeat(_ s: any RealtimeSocket) {
        heartbeatTask?.cancel()
        let interval = heartbeatInterval
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self else { return }
                guard await self.heartbeatTick(s) else { return }
            }
        }
    }

    /// Returns false when the connection was declared dead.
    private func heartbeatTick(_ s: any RealtimeSocket) async -> Bool {
        guard socket === s else { return false }
        if pendingHeartbeatRef != nil {
            // The previous heartbeat was never acknowledged: the socket is half-open.
            lastError = RealtimeError.heartbeatTimeout.localizedDescription
            s.close() // makes the pending receive() throw → reconnect
            return false
        }
        let ref = nextRef()
        pendingHeartbeatRef = ref
        do {
            try await s.send(RealtimeProtocol.heartbeatMessage(ref: ref))
            return socket === s
        } catch {
            s.close()
            return false
        }
    }

    // MARK: Debounce

    private func enqueue(_ change: RealtimeChange) {
        if change.table == "household_members" { pendingHouseholdMembershipChanged = true }
        pending.append(change)
        if pending.count > Self.maxPendingChanges {
            // Dropped events may include recipe DELETEs: demand a full reconciliation.
            pending.removeFirst(pending.count - Self.maxPendingChanges)
            pendingForceReconcile = true
        }
        scheduleFlush()
    }

    private func enqueueResync() {
        pendingResync = true
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        let delay = debounce
        flushTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.flush()
        }
    }

    private func flush() async {
        flushTask = nil
        guard running, !pending.isEmpty || pendingResync || pendingForceReconcile || pendingHouseholdMembershipChanged
        else { return }
        let batch = RealtimeChangeBatch(
            changes: pending,
            resubscribed: pendingResync,
            forceReconcile: pendingForceReconcile,
            householdMembershipChanged: pendingHouseholdMembershipChanged
        )
        pending = []
        pendingResync = false
        pendingForceReconcile = false
        pendingHouseholdMembershipChanged = false
        await onChanges(batch)
    }

    // MARK: Helpers

    private func nextRef() -> String {
        refCounter += 1
        return String(refCounter)
    }

    private func setState(_ new: State) {
        guard state != new else { return }
        state = new
        onStateChange?(new)
    }

    private static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}
