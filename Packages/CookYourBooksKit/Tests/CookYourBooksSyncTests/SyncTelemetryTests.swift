import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSearch
import CookYourBooksSync
import Foundation
import Testing

// MARK: - Helpers

private actor TelemetryTransport: HTTPTransport {
    private let route: @Sendable (HTTPRequest) async throws -> HTTPResponse
    private(set) var requests: [HTTPRequest] = []

    init(route: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse) {
        self.route = route
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        return try await route(request)
    }
}

private func json(_ obj: Any, status: Int = 200, headers: [String: String] = [:]) -> HTTPResponse {
    HTTPResponse(statusCode: status, headers: headers, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
}

private func jwt(_ claims: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: claims)
    let b64 = data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "header.\(b64).sig"
}

private let testConfig = SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon")

private func makeClient(_ transport: any HTTPTransport, session: Bool = true) -> SupabaseClient {
    SupabaseClient(
        config: testConfig,
        transport: transport,
        session: session ? AuthSession(
            accessToken: jwt(["sub": "user-42"]),
            refreshToken: "refresh-1",
            expiresAt: Date().addingTimeInterval(3600),
            userId: "user-42"
        ) : nil
    )
}

private func path(_ req: HTTPRequest) -> String { req.url.path }

/// No snapshot function (keyset path), one remote recipe, empty everything else.
private func serverWithOneRecipe(_ req: HTTPRequest) -> HTTPResponse {
    if path(req).contains("functions/v1/library-snapshot") { return HTTPResponse(statusCode: 404) }
    if req.method == "HEAD" { return HTTPResponse(statusCode: 200, headers: ["content-range": "*/0"]) }
    if path(req).hasSuffix("rest/v1/recipes"), req.method == "GET",
       !(req.url.query ?? "").contains("updated_at.gt") {
        return json([
            ["id": "r1", "collection_id": "c1", "title": "Soup", "updated_at": "2026-12-06T10:00:00Z", "ingredients": [], "instructions": []],
        ])
    }
    if path(req).hasSuffix("rpc/record_sync_transfer") { return HTTPResponse(statusCode: 204) }
    return json([Any]())
}

private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.withLock { value } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&value) } }
}

// MARK: - Transfer meter

@Suite("Sync telemetry: transfer meter")
struct TransferMeterTests {
    @Test("Requests outside a window are ignored; inside, they land in the current phase")
    func phaseAttribution() {
        let meter = TransferMeter()
        meter.recordTransfer(bytesDown: 999, bytesUp: 999)
        #expect(meter.snapshot().phases.isEmpty)

        meter.beginWindow()
        meter.setPhase(TransferMeter.Phase.push)
        meter.recordTransfer(bytesDown: 10, bytesUp: 300)
        meter.addRows(2)
        meter.setPhase(TransferMeter.Phase.recipes)
        meter.recordTransfer(bytesDown: 1000, bytesUp: 0)
        meter.recordTransfer(bytesDown: 500, bytesUp: 0)
        meter.addRows(7)
        let snap = meter.endWindow()
        meter.recordTransfer(bytesDown: 1, bytesUp: 1) // after close: ignored

        #expect(snap.phases["push"] == PhaseTransfer(bytesDown: 10, bytesUp: 300, requests: 1, rows: 2, durationMs: snap.phases["push"]!.durationMs))
        #expect(snap.phases["recipes"]?.bytesDown == 1500)
        #expect(snap.phases["recipes"]?.requests == 2)
        #expect(snap.phases["recipes"]?.rows == 7)
        #expect(snap.totalDown == 1510)
        #expect(snap.totalUp == 300)
        #expect(snap.totalRequests == 3)
        #expect(meter.snapshot() == snap)
    }

    @Test("record_sync_transfer events use the migration's keys and the web direction rule")
    func eventShape() {
        let snap = TransferMeterSnapshot(phases: [
            "push": PhaseTransfer(bytesDown: 50, bytesUp: 4000, requests: 2, rows: 3, durationMs: 12.4),
            "recipes": PhaseTransfer(bytesDown: 9000, bytesUp: 80, requests: 1, rows: 40, durationMs: 99.6),
            "other": PhaseTransfer(durationMs: 5), // no requests → dropped
        ])
        let events = snap.recordSyncTransferEvents()
        #expect(events.count == 2)
        for e in events {
            #expect(Set(e.keys) == ["direction", "phase", "rows", "bytes", "duration_ms", "requests"])
        }
        let push = events.first { $0["phase"] as? String == "push" }!
        #expect(push["direction"] as? String == "push")
        #expect(push["bytes"] as? Int == 4000)
        #expect(push["rows"] as? Int == 3)
        #expect(push["duration_ms"] as? Int == 12)
        let recipes = events.first { $0["phase"] as? String == "recipes" }!
        #expect(recipes["direction"] as? String == "pull")
        #expect(recipes["bytes"] as? Int == 9000)
        #expect(recipes["duration_ms"] as? Int == 100)
    }

    @Test("MeteredHTTPTransport prefers Content-Length, ignores it on HEAD, and counts failures")
    func meteredTransport() async throws {
        struct Boom: Error {}
        let inner = TelemetryTransport { req in
            switch req.url.lastPathComponent {
            case "gzipped": return HTTPResponse(statusCode: 200, headers: ["Content-Length": "120"], body: Data(count: 2000))
            case "plain": return HTTPResponse(statusCode: 200, body: Data(count: 64))
            case "head": return HTTPResponse(statusCode: 200, headers: ["content-length": "5000"])
            default: throw Boom()
            }
        }
        let meter = TransferMeter()
        let transport = MeteredHTTPTransport(wrapping: inner, meter: meter)
        meter.beginWindow()
        let base = URL(string: "https://x.co")!
        _ = try await transport.send(HTTPRequest(method: "POST", url: base.appending(path: "gzipped"), body: Data(count: 33)))
        _ = try await transport.send(HTTPRequest(url: base.appending(path: "plain")))
        _ = try await transport.send(HTTPRequest(method: "HEAD", url: base.appending(path: "head")))
        await #expect(throws: Boom.self) {
            _ = try await transport.send(HTTPRequest(method: "POST", url: base.appending(path: "fail"), body: Data(count: 7)))
        }
        let snap = meter.endWindow()
        #expect(snap.totalDown == 120 + 64 + 0)
        #expect(snap.totalUp == 33 + 7)
        #expect(snap.totalRequests == 4)
    }

    @Test("A sync cycle records per-phase transfer rows via record_sync_transfer")
    func syncRecordsTransfer() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let inner = TelemetryTransport { serverWithOneRecipe($0) }
        let meter = TransferMeter()
        let client = makeClient(MeteredHTTPTransport(wrapping: inner, meter: meter))
        let engine = SyncEngine(client: client, repository: repo, reconcileIntervalMs: .max, transferMeter: meter)

        let report = try await engine.syncNow()

        #expect(!meter.isMetering)
        let transfer = try #require(report.transfer)
        #expect(transfer.phases["recipes"]?.rows == 1)
        #expect((transfer.phases["recipes"]?.bytesDown ?? 0) > 0)
        #expect(transfer.phases["snapshot_meta"]?.requests == 1) // the 404'd snapshot attempt
        #expect(transfer.phases["tail"].map { $0.requests > 0 } == true)

        let reqs = await inner.requests
        let rpc = try #require(reqs.last)
        #expect(path(rpc).hasSuffix("rest/v1/rpc/record_sync_transfer"))
        let body = try #require(rpc.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(body["p_cycle_id"] as? String == report.cycleId)
        #expect(UUID(uuidString: report.cycleId ?? "") != nil)
        let events = try #require(body["p_events"] as? [[String: Any]])
        #expect(events.contains { $0["phase"] as? String == "recipes" && $0["direction"] as? String == "pull" && $0["rows"] as? Int == 1 })
        // The flush itself is not metered.
        #expect(!transfer.phases.keys.contains { $0.contains("record") })
        #expect(transfer.totalRequests == reqs.count - 1)
    }

    @Test("A failing record_sync_transfer never fails the sync")
    func transferFailureIsSwallowed() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let inner = TelemetryTransport { req in
            if path(req).hasSuffix("rpc/record_sync_transfer") {
                return json(["message": "function record_sync_transfer does not exist"], status: 404)
            }
            return serverWithOneRecipe(req)
        }
        let meter = TransferMeter()
        let engine = SyncEngine(
            client: makeClient(MeteredHTTPTransport(wrapping: inner, meter: meter)),
            repository: repo, reconcileIntervalMs: .max, transferMeter: meter
        )
        let report = try await engine.syncNow()
        #expect(report.recipesPulled == 1)
        #expect(report.transfer != nil)
        #expect(await inner.requests.contains { path($0).hasSuffix("rpc/record_sync_transfer") })
    }

    @Test("An unmetered engine never calls record_sync_transfer")
    func unmeteredEngine() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let inner = TelemetryTransport { serverWithOneRecipe($0) }
        let report = try await SyncEngine(client: makeClient(inner), repository: repo, reconcileIntervalMs: .max).syncNow()
        #expect(report.transfer == nil)
        #expect(report.cycleId == nil)
        #expect(!(await inner.requests.contains { path($0).hasSuffix("rpc/record_sync_transfer") }))
    }
}

// MARK: - Query embedder

@Suite("Sync telemetry: Supabase query embedder")
struct SupabaseQueryEmbedderTests {
    private static func vector(_ seed: Float) -> [Float] {
        var v = [Float](repeating: 0, count: 384)
        v[0] = seed
        return v
    }

    @Test("Calls embed-query once per normalized query and serves repeats from the LRU")
    func cachesQueries() async throws {
        let transport = TelemetryTransport { req in
            #expect(path(req).hasSuffix("functions/v1/embed-query"))
            return json(["embedding": Self.vector(1).map(Double.init), "model": "gte-small"])
        }
        let embedder = SupabaseQueryEmbedder(client: makeClient(transport))
        let a = try await embedder.embed("Tofu  Bowl")
        let b = try await embedder.embed("  tofu bowl ")
        #expect(a.count == 384)
        #expect(a == b)
        let reqs = await transport.requests
        #expect(reqs.count == 1)
        let body = try #require(reqs[0].body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(body["query"] as? String == "tofu bowl")
        #expect(reqs[0].headers["Authorization"]?.hasPrefix("Bearer ") == true)
    }

    @Test("LRU evicts the least recently used query")
    func lruEviction() async throws {
        let transport = TelemetryTransport { _ in json(["embedding": [0.5, 0.5], "model": "gte-small"]) }
        let embedder = SupabaseQueryEmbedder(client: makeClient(transport), cacheCapacity: 2)
        _ = try await embedder.embed("a")
        _ = try await embedder.embed("b")
        _ = try await embedder.embed("a") // a is now most recent
        _ = try await embedder.embed("c") // evicts b
        #expect(await embedder.cachedQueryCount == 2)
        _ = try await embedder.embed("a") // cached
        #expect(await transport.requests.count == 3)
        _ = try await embedder.embed("b") // refetched
        #expect(await transport.requests.count == 4)
    }

    @Test("Undeployed function, no session, and timeouts map to QueryEmbedderError")
    func errorMapping() async throws {
        let notDeployed = SupabaseQueryEmbedder(client: makeClient(TelemetryTransport { _ in HTTPResponse(statusCode: 404) }))
        await #expect(throws: QueryEmbedderError.unavailable("embed-query is not deployed")) {
            _ = try await notDeployed.embed("x")
        }

        let signedOut = SupabaseQueryEmbedder(client: makeClient(TelemetryTransport { _ in json([:]) }, session: false))
        await #expect(throws: QueryEmbedderError.unavailable("not signed in")) {
            _ = try await signedOut.embed("x")
        }

        let slow = SupabaseQueryEmbedder(
            client: makeClient(TelemetryTransport { _ in
                try await Task.sleep(for: .seconds(10))
                return json(["embedding": [1.0], "model": "gte-small"])
            }),
            timeout: .milliseconds(50)
        )
        let start = ContinuousClock.now
        await #expect(throws: QueryEmbedderError.timedOut) { _ = try await slow.embed("x") }
        #expect(start.duration(to: .now) < .seconds(5))

        let wrongModel = SupabaseQueryEmbedder(client: makeClient(TelemetryTransport { _ in json(["embedding": [1.0], "model": "other"]) }))
        await #expect(throws: QueryEmbedderError.self) { _ = try await wrongModel.embed("x") }
    }

    @Test("After a failure the embedder fails fast until the cooldown is reset")
    func failureCooldown() async throws {
        let up = Box(false)
        let transport = TelemetryTransport { _ in
            up.get() ? json(["embedding": [1.0, 0.0], "model": "gte-small"]) : HTTPResponse(statusCode: 503)
        }
        let embedder = SupabaseQueryEmbedder(client: makeClient(transport), failureCooldown: .seconds(60))
        await #expect(throws: QueryEmbedderError.self) { _ = try await embedder.embed("one") }
        up.mutate { $0 = true }
        await #expect(throws: QueryEmbedderError.self) { _ = try await embedder.embed("two") }
        #expect(await transport.requests.count == 1) // second call never hit the network
        #expect(await embedder.lastFailure != nil)
        await embedder.resetCooldown()
        #expect(try await embedder.embed("two") == [1.0, 0.0])
        #expect(await embedder.lastFailure == nil)
    }

    @Test("A URLSession cancellation rethrows CancellationError and never starts the cooldown")
    func cancellationSkipsCooldown() async throws {
        let up = Box(false)
        let transport = TelemetryTransport { _ in
            guard up.get() else { throw URLError(.cancelled) }
            return json(["embedding": [1.0, 0.0], "model": "gte-small"])
        }
        let embedder = SupabaseQueryEmbedder(client: makeClient(transport), failureCooldown: .seconds(60))
        await #expect(throws: CancellationError.self) { _ = try await embedder.embed("one") }
        #expect(await embedder.lastFailure == nil)
        up.mutate { $0 = true }
        #expect(try await embedder.embed("two") == [1.0, 0.0]) // not cooling down
        #expect(await transport.requests.count == 2)
    }

    @Test("The timeout is enforced even while a shared token refresh is stalled")
    func timeoutBeatsStalledRefresh() async throws {
        let transport = TelemetryTransport { req in
            if path(req).hasSuffix("auth/v1/token") {
                // An unstructured refresh task: cancelling the request can't interrupt it.
                try? await Task.sleep(for: .seconds(3))
                return json(["access_token": jwt(["sub": "user-42"]), "refresh_token": "r2", "expires_in": 3600,
                             "user": ["id": "user-42"]])
            }
            return json(["embedding": [1.0], "model": "gte-small"])
        }
        let client = SupabaseClient(
            config: testConfig,
            transport: transport,
            session: AuthSession(
                accessToken: jwt(["sub": "user-42"]), refreshToken: "refresh-1",
                expiresAt: Date().addingTimeInterval(-60), userId: "user-42"
            )
        )
        let embedder = SupabaseQueryEmbedder(client: client, timeout: .milliseconds(100))
        let start = ContinuousClock.now
        await #expect(throws: QueryEmbedderError.timedOut) { _ = try await embedder.embed("x") }
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test("HybridSearchEngine falls back to FTS5 when embed-query is unreachable")
    func hybridFallbackEndToEnd() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        try repo.saveCollection(.personal(id: "c1", ownerId: "u1", title: "F"), ownerId: "u1")
        try repo.saveRecipe(Recipe(id: "r1", title: "Tofu Bowl"), collectionId: "c1")
        try repo.upsertEmbeddingsBatch([RecipeEmbeddingRecord(recipeId: "r1", vector: Self.vector(1), textHash: "h")])
        let transport = TelemetryTransport { _ in throw URLError(.notConnectedToInternet) }
        let engine = HybridSearchEngine(repository: repo, embedder: SupabaseQueryEmbedder(client: makeClient(transport)))
        let response = try await engine.search(ownerId: "u1", query: "tofu")
        #expect(response.timing.mode == SearchMode.fts5Fallback)
        #expect(response.hits.map(\.recipeId) == ["r1"])
    }
}

// MARK: - Realtime

/// Scriptable in-memory socket: the test pushes server frames, the subscriber's sends are recorded.
private final class FakeSocket: RealtimeSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, Error>?
    private var closed = false
    private(set) var sent: [String] = []
    /// Auto-reply ok to joins (and optionally heartbeats).
    let autoJoin: Bool
    let ackHeartbeats: Bool
    /// When false, `close()` doesn't wake a pending `receive()` (a sluggish transport),
    /// so a retired connection can still observe a late frame.
    let closeUnblocks: Bool

    init(autoJoin: Bool = true, ackHeartbeats: Bool = true, closeUnblocks: Bool = true) {
        self.autoJoin = autoJoin
        self.ackHeartbeats = ackHeartbeats
        self.closeUnblocks = closeUnblocks
    }

    var isClosed: Bool { lock.withLock { closed } }
    var sentMessages: [String] { lock.withLock { sent } }

    func send(_ text: String) async throws {
        let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        let shouldThrow = lock.withLock { () -> Bool in
            if closed { return true }
            sent.append(text)
            return false
        }
        if shouldThrow { throw URLError(.networkConnectionLost) }
        let event = obj["event"] as? String
        let ref = obj["ref"] as? String ?? ""
        let topic = obj["topic"] as? String ?? ""
        if event == "phx_join", autoJoin {
            push(#"{"event":"phx_reply","topic":"\#(topic)","ref":"\#(ref)","payload":{"status":"ok","response":{"postgres_changes":[]}}}"#)
        } else if event == "heartbeat", ackHeartbeats {
            push(#"{"event":"phx_reply","topic":"phoenix","ref":"\#(ref)","payload":{"status":"ok","response":{}}}"#)
        }
    }

    func push(_ frame: String) {
        let w: CheckedContinuation<String, Error>? = lock.withLock { () -> CheckedContinuation<String, Error>? in
            if let waiter {
                self.waiter = nil
                return waiter
            }
            inbox.append(frame)
            return nil
        }
        w?.resume(returning: frame)
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, Error>) in
            let action: (String?, Bool) = lock.withLock {
                if closed { return (nil, true) }
                if !inbox.isEmpty { return (inbox.removeFirst(), false) }
                waiter = c
                return (nil, false)
            }
            if action.1 { c.resume(throwing: URLError(.networkConnectionLost)) }
            else if let frame = action.0 { c.resume(returning: frame) }
        }
    }

    func close() {
        let w: CheckedContinuation<String, Error>? = lock.withLock {
            closed = true
            guard closeUnblocks else { return nil }
            defer { waiter = nil }
            return waiter
        }
        w?.resume(throwing: URLError(.networkConnectionLost))
    }
}

private final class SocketFactoryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [FakeSocket] = []
    private let make: @Sendable () -> FakeSocket
    init(make: @escaping @Sendable () -> FakeSocket = { FakeSocket() }) { self.make = make }
    func next() -> FakeSocket {
        let s = make()
        lock.withLock { sockets.append(s) }
        return s
    }
    var all: [FakeSocket] { lock.withLock { sockets } }
}

private func changeFrame(table: String, type: String, id: String? = nil, oldId: String? = nil) -> String {
    let record = id.map { #"{"id":"\#($0)"}"# } ?? "{}"
    let old = oldId.map { #"{"id":"\#($0)"}"# } ?? "{}"
    return #"{"event":"postgres_changes","topic":"realtime:cyb:u1","ref":null,"payload":{"ids":[1],"data":{"schema":"public","table":"\#(table)","type":"\#(type)","commit_timestamp":"2026-12-19T00:00:00Z","record":\#(record),"old_record":\#(old)}}}"#
}

private func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@Suite("Sync telemetry: realtime")
struct RealtimeTests {
    @Test("Socket URL, topic and the join payload match the Supabase Realtime wire format")
    func joinWireFormat() throws {
        #expect(RealtimeProtocol.socketURL(config: testConfig).absoluteString
            == "wss://example.supabase.co/realtime/v1/websocket?apikey=anon&vsn=1.0.0")
        let local = SupabaseConfig(url: URL(string: "http://127.0.0.1:54421")!, anonKey: "k")
        #expect(RealtimeProtocol.socketURL(config: local).scheme == "ws")

        let bindings = RealtimeBinding.syncBindings(ownerId: "u1", householdId: "h1")
        let msg = RealtimeProtocol.joinMessage(topic: "realtime:cyb:u1", bindings: bindings, accessToken: "tok", ref: "1")
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(msg.utf8)) as? [String: Any])
        #expect(obj["event"] as? String == "phx_join")
        #expect(obj["topic"] as? String == "realtime:cyb:u1")
        #expect(obj["ref"] as? String == "1")
        #expect(obj["join_ref"] as? String == "1")
        let payload = try #require(obj["payload"] as? [String: Any])
        #expect(payload["access_token"] as? String == "tok")
        let changes = try #require((payload["config"] as? [String: Any])?["postgres_changes"] as? [[String: Any]])
        let tables = Set(changes.compactMap { $0["table"] as? String })
        #expect(tables.isSuperset(of: ["recipe_collections", "recipes", "collection_notes", "cooking_events", "recipe_tags", "household_members"]))
        // Recipe deletes are unfiltered (DELETE payloads only carry the PK).
        #expect(changes.contains { $0["table"] as? String == "recipes" && $0["event"] as? String == "DELETE" && $0["filter"] == nil })
        #expect(changes.contains { $0["table"] as? String == "household_members" && $0["filter"] as? String == "household_id=eq.h1" })

        // Co-members' embeddings wake the household pull too.
        #expect(changes.contains { $0["table"] as? String == "recipe_embeddings" && $0["filter"] as? String == "household_id=eq.h1" })

        let solo = RealtimeBinding.syncBindings(ownerId: "u1", householdId: nil)
        #expect(!solo.contains { $0.table == "recipe_embeddings" && $0.filter?.hasPrefix("household_id") == true })
        #expect(!solo.contains { $0.table == "household_members" })
        #expect(solo.allSatisfy { $0.filter == nil || $0.filter == "owner_id=eq.u1" })
    }

    @Test("Parses replies, postgres_changes, system and close frames")
    func parsing() {
        #expect(RealtimeProtocol.parse(#"{"event":"phx_reply","ref":"3","payload":{"status":"ok","response":{}}}"#)
            == .reply(ref: "3", ok: true, reason: nil))
        #expect(RealtimeProtocol.parse(#"{"event":"phx_reply","ref":"1","payload":{"status":"error","response":{"reason":"bad token"}}}"#)
            == .reply(ref: "1", ok: false, reason: "bad token"))
        #expect(RealtimeProtocol.parse(changeFrame(table: "recipes", type: "DELETE", oldId: "r9"))
            == .change(RealtimeChange(table: "recipes", type: "DELETE", recordId: nil, oldRecordId: "r9")))
        #expect(RealtimeProtocol.parse(#"{"event":"system","payload":{"status":"error","message":"Token has expired"}}"#)
            == .system(ok: false, message: "Token has expired"))
        #expect(RealtimeProtocol.parse(#"{"event":"phx_close","payload":{}}"#) == .channelClosed)
        #expect(RealtimeProtocol.parse(#"{"event":"presence_state","payload":{}}"#) == .ignored)
        #expect(RealtimeProtocol.parse("not json") == nil)
    }

    @Test("Backoff doubles from 1s and caps at 30s; jitter only shortens")
    func backoff() {
        #expect(RealtimeProtocol.backoffDelay(attempt: 1) == .seconds(1))
        #expect(RealtimeProtocol.backoffDelay(attempt: 2) == .seconds(2))
        #expect(RealtimeProtocol.backoffDelay(attempt: 4) == .seconds(8))
        #expect(RealtimeProtocol.backoffDelay(attempt: 6) == .seconds(30))
        #expect(RealtimeProtocol.backoffDelay(attempt: 50) == .seconds(30))
        #expect(RealtimeProtocol.backoffDelay(attempt: 6, jitter: 1) == .seconds(24))
    }

    @Test("Changes are coalesced into one debounced batch")
    func debouncedBatch() async throws {
        let factory = SocketFactoryBox()
        let batches = Box<[RealtimeChangeBatch]>([])
        let sub = RealtimeSubscriber(
            config: testConfig, ownerId: "u1", householdId: "h1",
            heartbeat: .seconds(60), debounce: .milliseconds(100),
            socketFactory: { _ in factory.next() },
            backoff: { _ in .milliseconds(20) },
            tokenProvider: { "tok" },
            onChanges: { b in batches.mutate { $0.append(b) } }
        )
        await sub.start()
        #expect(await waitUntil { await sub.state == .subscribed })
        let socket = try #require(factory.all.first)
        socket.push(changeFrame(table: "recipes", type: "UPDATE", id: "r1"))
        socket.push(changeFrame(table: "recipes", type: "DELETE", oldId: "r2"))
        socket.push(changeFrame(table: "household_members", type: "UPDATE", id: "m1"))
        #expect(await waitUntil { batches.get().count == 1 })
        try await Task.sleep(for: .milliseconds(200))
        let batch = try #require(batches.get().first)
        #expect(batches.get().count == 1)
        #expect(batch.changes.count == 3)
        #expect(!batch.resubscribed)
        #expect(batch.deletedRecipeIds == ["r2"])
        #expect(batch.householdMembershipChanged)
        #expect(batch.tables == ["recipes", "household_members"])

        let joined = socket.sentMessages.first ?? ""
        #expect(joined.contains("\"phx_join\"") && joined.contains("\"tok\""))
        await sub.stop()
        #expect(await sub.state == .stopped)
    }

    @Test("Overflow keeps the force-reconcile and membership signals")
    func overflowPreservesSignals() async throws {
        let factory = SocketFactoryBox()
        let batches = Box<[RealtimeChangeBatch]>([])
        let sub = RealtimeSubscriber(
            config: testConfig, ownerId: "u1", householdId: "h1",
            heartbeat: .seconds(60), debounce: .milliseconds(500),
            socketFactory: { _ in factory.next() },
            backoff: { _ in .milliseconds(20) },
            tokenProvider: { "tok" },
            onChanges: { b in batches.mutate { $0.append(b) } }
        )
        await sub.start()
        #expect(await waitUntil { await sub.state == .subscribed })
        let socket = try #require(factory.all.first)
        socket.push(changeFrame(table: "household_members", type: "UPDATE", id: "m1"))
        socket.push(changeFrame(table: "recipes", type: "DELETE", oldId: "gone"))
        for i in 0..<510 { socket.push(changeFrame(table: "recipes", type: "UPDATE", id: "r\(i)")) }
        #expect(await waitUntil { !batches.get().isEmpty })
        let batch = try #require(batches.get().first)
        #expect(batch.changes.count == 500)
        #expect(!batch.changes.contains { $0.table == "household_members" })
        #expect(batch.deletedRecipeIds.isEmpty) // the DELETE event itself was dropped…
        #expect(batch.forceReconcile) // …but the need to reconcile was not
        #expect(batch.householdMembershipChanged)
        await sub.stop()
    }

    @Test("A retired socket's late frames never reach a restarted subscriber")
    func staleSocketRejected() async throws {
        let factory = SocketFactoryBox { FakeSocket(closeUnblocks: false) }
        let batches = Box<[RealtimeChangeBatch]>([])
        let sub = RealtimeSubscriber(
            config: testConfig, ownerId: "u1", householdId: nil,
            heartbeat: .seconds(60), debounce: .milliseconds(30),
            socketFactory: { _ in factory.next() },
            backoff: { _ in .milliseconds(20) },
            tokenProvider: { "tok" },
            onChanges: { b in batches.mutate { $0.append(b) } }
        )
        await sub.start()
        #expect(await waitUntil { await sub.state == .subscribed })
        await sub.stop()
        await sub.start()
        #expect(await waitUntil { factory.all.count == 2 })
        #expect(await waitUntil { await sub.state == .subscribed })
        // The first connection is still parked in receive(); feed it a late frame.
        factory.all[0].push(changeFrame(table: "recipes", type: "UPDATE", id: "stale"))
        factory.all[0].push(#"{"event":"phx_error","payload":{"reason":"stale boom"}}"#)
        try await Task.sleep(for: .milliseconds(200))
        // (A restart re-joins, so a catch-up `resubscribed` batch is expected — but nothing stale.)
        #expect(batches.get().allSatisfy { $0.changes.isEmpty })
        #expect(await sub.state == .subscribed)
        #expect(await sub.lastFailure == nil)
        // The live socket still delivers.
        factory.all[1].push(changeFrame(table: "recipes", type: "UPDATE", id: "live"))
        #expect(await waitUntil { batches.get().contains { $0.changes.contains { $0.recordId == "live" } } })
        #expect(!batches.get().contains { $0.changes.contains { $0.recordId == "stale" } })
        await sub.stop()
        #expect(factory.all[1].isClosed)
    }

    @Test("A dropped socket reconnects with backoff and reports a resubscribe batch")
    func reconnects() async throws {
        let factory = SocketFactoryBox()
        let batches = Box<[RealtimeChangeBatch]>([])
        let tokens = Box(0)
        let sub = RealtimeSubscriber(
            config: testConfig, ownerId: "u1", householdId: nil,
            heartbeat: .seconds(60), debounce: .milliseconds(30),
            socketFactory: { _ in factory.next() },
            backoff: { _ in .milliseconds(20) },
            tokenProvider: { tokens.mutate { $0 += 1 }; return "tok-\(tokens.get())" },
            onChanges: { b in batches.mutate { $0.append(b) } }
        )
        await sub.start()
        #expect(await waitUntil { await sub.state == .subscribed })
        factory.all[0].close()
        #expect(await waitUntil { factory.all.count == 2 })
        #expect(await waitUntil { await sub.state == .subscribed })
        #expect(await waitUntil { batches.get().contains { $0.resubscribed } })
        // A fresh token is fetched for every connection.
        #expect(factory.all[1].sentMessages.first?.contains("tok-2") == true)
        await sub.stop()
    }

    @Test("An unacknowledged heartbeat tears down the half-open socket")
    func heartbeatTimeout() async throws {
        let factory = SocketFactoryBox { FakeSocket(ackHeartbeats: false) }
        let sub = RealtimeSubscriber(
            config: testConfig, ownerId: "u1", householdId: nil,
            heartbeat: .milliseconds(40), debounce: .milliseconds(30),
            socketFactory: { _ in factory.next() },
            backoff: { _ in .milliseconds(20) },
            tokenProvider: { "tok" },
            onChanges: { _ in }
        )
        await sub.start()
        #expect(await waitUntil { factory.all.count >= 2 })
        #expect(factory.all[0].isClosed)
        #expect(factory.all[0].sentMessages.contains { $0.contains("\"heartbeat\"") })
        await sub.stop()
    }

    @Test("A rejected join backs off and retries instead of spinning")
    func rejectedJoin() async throws {
        let factory = SocketFactoryBox { FakeSocket(autoJoin: false) }
        let attempts = Box<[Int]>([])
        let sub = RealtimeSubscriber(
            config: testConfig, ownerId: "u1", householdId: nil,
            heartbeat: .seconds(60), debounce: .milliseconds(30),
            socketFactory: { _ in
                let s = factory.next()
                Task {
                    try? await Task.sleep(for: .milliseconds(5))
                    s.push(#"{"event":"phx_reply","ref":"\#(factory.all.count)","payload":{"status":"error","response":{"reason":"denied"}}}"#)
                }
                return s
            },
            backoff: { n in attempts.mutate { $0.append(n) }; return .milliseconds(10) },
            tokenProvider: { "tok" },
            onChanges: { _ in }
        )
        await sub.start()
        #expect(await waitUntil { attempts.get().count >= 3 })
        #expect(Array(attempts.get().prefix(3)) == [1, 2, 3])
        #expect(await sub.lastFailure?.contains("denied") == true)
        await sub.stop()
    }
}

// MARK: - Repository diagnostics

@Suite("Sync telemetry: repository diagnostics")
struct RepositoryDiagnosticsTests {
    @Test("Outbox and watermark inspection helpers")
    func inspectionHelpers() throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        try repo.saveCollection(.personal(id: "c1", ownerId: "u1", title: "Mine"), ownerId: "u1")
        try repo.saveRecipe(Recipe(id: "r1", title: "Soup"), collectionId: "c1")
        let outbox = try repo.listOutboxEntries()
        #expect(outbox.count == (try repo.countPendingOutbox()))
        #expect(outbox.map(\.id) == outbox.map(\.id).sorted { ($0 ?? 0) < ($1 ?? 0) })
        #expect(try repo.listOutboxEntries(limit: 1).count == min(1, outbox.count))
        #expect(try repo.containsRecipe(id: "r1"))
        #expect(!(try repo.containsRecipe(id: "nope")))
        #expect(try repo.countEmbeddingVectors() == 0)

        for topic in [
            "recipes:u1", "household_recipes:u1:h1", "household_embeddings:u1:h1",
            "household_recipes:u2:h1", "reconcile:u1",
        ] {
            try repo.saveSyncState(SyncStateRecord(topic: topic, highWaterMark: 5, highWaterTs: "2026-12-01T00:00:00Z", highWaterId: "x"))
        }
        let before = try repo.listSyncState().map(\.topic)
        #expect(before == [
            "household_embeddings:u1:h1", "household_recipes:u1:h1", "household_recipes:u2:h1", "recipes:u1", "reconcile:u1",
        ])
        try repo.resetHouseholdWatermarks(ownerId: "u1")
        let after = try repo.listSyncState().map(\.topic)
        #expect(after == ["household_recipes:u2:h1", "recipes:u1", "reconcile:u1"])
    }
}
