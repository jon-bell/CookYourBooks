import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSearch
import Foundation

public struct SyncCycleReport: Sendable, Hashable {
    public let usedSnapshot: Bool
    public let collectionsPulled: Int
    public let recipesPulled: Int
    public let bodiesPulled: Int
    public let outboxPushed: Int
    public let bytesPulled: Int
    public let durationMs: Double
    /// Rows pulled for the tail topics (tags, cooking events, notes, conversion rules, embeddings).
    public let auxiliaryRowsPulled: Int
    /// Local rows removed because they were deleted on the server (or became unreadable).
    public let rowsRemoved: Int
    /// The outbox push stopped on this error. The cycle still pulled; the failed
    /// entry stays at the head of the FIFO and is retried next cycle.
    public let pushError: String?
    /// Non-fatal problems (e.g. a skipped delete reconciliation).
    public let warnings: [String]
    /// Per-phase bytes/requests measured by the engine's `TransferMeter` (nil when unmetered).
    public let transfer: TransferMeterSnapshot?
    /// The `cycle_id` the transfer rows were recorded under (nil when unmetered).
    public let cycleId: String?

    public init(
        usedSnapshot: Bool,
        collectionsPulled: Int,
        recipesPulled: Int,
        bodiesPulled: Int,
        outboxPushed: Int,
        bytesPulled: Int,
        durationMs: Double,
        auxiliaryRowsPulled: Int = 0,
        rowsRemoved: Int = 0,
        pushError: String? = nil,
        warnings: [String] = [],
        transfer: TransferMeterSnapshot? = nil,
        cycleId: String? = nil
    ) {
        self.usedSnapshot = usedSnapshot
        self.collectionsPulled = collectionsPulled
        self.recipesPulled = recipesPulled
        self.bodiesPulled = bodiesPulled
        self.outboxPushed = outboxPushed
        self.bytesPulled = bytesPulled
        self.durationMs = durationMs
        self.auxiliaryRowsPulled = auxiliaryRowsPulled
        self.rowsRemoved = rowsRemoved
        self.pushError = pushError
        self.warnings = warnings
        self.transfer = transfer
        self.cycleId = cycleId
    }
}

public enum SyncPhase: String, Sendable {
    case idle
    case pushingOutbox
    case pullingSnapshotMeta
    case pullingSnapshotBodies
    case pullingIncremental
    case pullingAuxiliary
    case pullingHousehold
    case reconcilingDeletes
    case completed
    case failed
}

/// High-performance Swift sync engine matching the Supabase wire protocol.
///
/// - Progressive 2-stage `library-snapshot` (columnar MessagePack: `meta` -> `bodies`)
/// - Composite `(updated_at, id)` keyset incremental pulls for every synced table
/// - Transactional FIFO outbox pusher batching 25 recipes per `save_recipes_graph` RPC
/// - Household co-member content: snapshot on first load, keyset afterwards, and
///   eviction of content the viewer can no longer read
/// - Delete reconciliation (count probe, then id-set diff on mismatch), since
///   `updated_at` keyset pulls never observe server-side deletes
public actor SyncEngine {
    public static let recipeSaveChunkSize = 25
    public static let keysetPageSize = 500
    /// Smaller page size for `recipe_embeddings` (each row carries a 768-float vector
    /// ~4.5 KB JSON) so pages stay fast and never trip Micro's 8s statement timeout.
    public static let embeddingPageSize = 250
    public static let idPageSize = 1000
    /// Default minimum spacing between delete reconciliations.
    public static let defaultReconcileIntervalMs: Int64 = 5 * 60 * 1000

    private let client: SupabaseClient
    private let repository: LibraryRepository
    private let searchEngine: HybridSearchEngine?
    private let reconcileIntervalMs: Int64
    private let transferMeter: TransferMeter?
    private var operationTail: Task<Void, Never>?
    private var boundOwnerId: String?
    public private(set) var phase: SyncPhase = .idle

    private struct PullTally {
        var collections = 0
        var recipes = 0
        var bodies = 0
        var auxiliary = 0
        var bytes = 0
        var removed = 0
        var usedSnapshot = false
        var warnings: [String] = []
    }

    public init(
        client: SupabaseClient,
        repository: LibraryRepository,
        searchEngine: HybridSearchEngine? = nil,
        reconcileIntervalMs: Int64 = SyncEngine.defaultReconcileIntervalMs,
        transferMeter: TransferMeter? = nil
    ) {
        self.client = client
        self.repository = repository
        self.searchEngine = searchEngine
        self.reconcileIntervalMs = reconcileIntervalMs
        self.transferMeter = transferMeter
    }

    /// Tag subsequent requests with a `/data-usage` phase label.
    private func meterPhase(_ name: String) {
        transferMeter?.setPhase(name)
    }

    /// Close the meter window and best-effort record one `sync_transfer_events` row per
    /// metered phase via `record_sync_transfer(p_cycle_id, p_events)`. Runs after the
    /// window closes so it doesn't measure itself; any failure is swallowed — metrics
    /// must never surface as a sync error.
    private func finishMetering(cycleId: String) async -> TransferMeterSnapshot? {
        guard let meter = transferMeter else { return nil }
        let snap = meter.endWindow()
        let events = snap.recordSyncTransferEvents()
        guard !events.isEmpty, !Task.isCancelled else { return snap }
        if let body = try? JSONSerialization.data(withJSONObject: ["p_cycle_id": cycleId, "p_events": events]) {
            _ = try? await client.rpc("record_sync_transfer", jsonBody: body)
        }
        return snap
    }

    /// Execute one full sync cycle: prune tombstones -> drain outbox -> pull own ->
    /// pull tail topics -> pull household -> reconcile deletes.
    ///
    /// A push failure does not abort the cycle: pulls still run (pending local edits
    /// are protected from being overwritten by the repository's outbox guard) and the
    /// failure is reported in `SyncCycleReport.pushError`.
    public func syncNow(
        onMetaHydrated: (@Sendable () -> Void)? = nil,
        forceReconcile: Bool = false
    ) async throws -> SyncCycleReport {
        try await runSerially {
            try await self.runCycle(onMetaHydrated: onMetaHydrated, forceReconcile: forceReconcile)
        }
    }

    private func runSerially<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let generation = await client.sessionGeneration
        let prior = operationTail
        let task = Task {
            await prior?.value
            try Task.checkCancellation()
            return try await SupabaseClient.$expectedSessionGeneration.withValue(generation) {
                try await operation()
            }
        }
        operationTail = Task { _ = await task.result }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func syncSession() async throws -> AuthSession {
        let session = try await client.validSession()
        guard boundOwnerId == nil || boundOwnerId == session.userId else { throw SupabaseError.unauthenticated }
        boundOwnerId = session.userId
        return session
    }

    private func runCycle(
        onMetaHydrated: (@Sendable () -> Void)?,
        forceReconcile: Bool
    ) async throws -> SyncCycleReport {
        let session = try await syncSession()
        let ownerId = session.userId
        let start = ContinuousClock.now
        var tally = PullTally()
        let cycleId = UUID().uuidString.lowercased()
        transferMeter?.beginWindow()

        do {
            let household = try await resolveHousehold(session: session, tally: &tally)
            try repository.pruneDeleteTombstones()

            // 1. Drain local outbox first so pending edits land before pulling.
            phase = .pushingOutbox
            meterPhase(TransferMeter.Phase.push)
            let push = await drainOutbox(ownerId: ownerId)
            transferMeter?.addRows(push.pushed)
            if let error = push.error as? CancellationError { throw error }
            try Task.checkCancellation()

            // 2. Own library: first-load snapshot if no recipe cursor yet, else incremental keyset.
            try await pullOwnLibrary(ownerId: ownerId, onMetaHydrated: onMetaHydrated, tally: &tally)

            // 3. Own tail topics.
            phase = .pullingAuxiliary
            meterPhase(TransferMeter.Phase.tail)
            try await pullOwnAuxiliary(ownerId: ownerId, tally: &tally)

            // 4. Household shared content (JWT `household_id` claim).
            phase = .pullingHousehold
            if let household {
                try await pullHousehold(ownerId: ownerId, context: household, tally: &tally)
            }

            // 5. Drop rows deleted elsewhere (best-effort; throttled).
            try await reconcileIfDue(ownerId: ownerId, household: household, force: forceReconcile, tally: &tally)

            if tally.recipes > 0 || tally.bodies > 0 || tally.auxiliary > 0 || tally.removed > 0 {
                await searchEngine?.invalidateVectors()
            }

            phase = .completed
            let transfer = await finishMetering(cycleId: cycleId)
            let dur = start.duration(to: .now)
            let ms = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
            return SyncCycleReport(
                usedSnapshot: tally.usedSnapshot,
                collectionsPulled: tally.collections,
                recipesPulled: tally.recipes,
                bodiesPulled: tally.bodies,
                outboxPushed: push.pushed,
                bytesPulled: tally.bytes,
                durationMs: ms,
                auxiliaryRowsPulled: tally.auxiliary,
                rowsRemoved: tally.removed,
                pushError: push.error.map { $0.localizedDescription },
                warnings: tally.warnings,
                transfer: transfer,
                cycleId: transfer == nil ? nil : cycleId
            )
        } catch {
            phase = .failed
            if error is CancellationError {
                transferMeter?.endWindow()
            } else {
                _ = await finishMetering(cycleId: cycleId)
            }
            if tally.recipes > 0 || tally.bodies > 0 || tally.auxiliary > 0 || tally.removed > 0 {
                await searchEngine?.invalidateVectors()
            }
            throw error
        }
    }

    // MARK: - Own Library

    private func pullOwnLibrary(
        ownerId: String,
        onMetaHydrated: (@Sendable () -> Void)?,
        tally: inout PullTally
    ) async throws {
        let recipeTopic = "recipes:\(ownerId)"
        let collectionTopic = "collections:\(ownerId)"
        let cursor = try repository.getSyncState(topic: recipeTopic)

        if cursor.highWaterTs.isEmpty && cursor.highWaterMark == 0 {
            do {
                let snap = try await pullFullSnapshot(
                    scope: "own",
                    householdId: nil,
                    coMemberIds: nil,
                    sharedHouseholdId: nil,
                    collectionTopic: collectionTopic,
                    recipeTopic: recipeTopic,
                    onMetaHydrated: onMetaHydrated
                )
                tally.usedSnapshot = true
                tally.collections += snap.collections
                tally.recipes += snap.recipes
                tally.bodies += snap.bodies
                tally.bytes += snap.bytes
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to the paginated keyset pull (matches the web sync contract).
                // Any cards the meta stage already wrote get their bodies from the full rows.
            }
        }

        phase = .pullingIncremental
        meterPhase(TransferMeter.Phase.collections)
        let ownFilter = [URLQueryItem(name: "owner_id", value: "eq.\(ownerId)")]
        tally.collections += try await pullCollections(filters: ownFilter, topic: collectionTopic, sharedHouseholdId: nil, tally: &tally)
        meterPhase(TransferMeter.Phase.recipes)
        tally.recipes += try await pullRecipes(filters: ownFilter, topic: recipeTopic, tally: &tally)
        onMetaHydrated?()
    }

    private func pullOwnAuxiliary(ownerId: String, tally: inout PullTally) async throws {
        let f = [URLQueryItem(name: "owner_id", value: "eq.\(ownerId)")]
        tally.auxiliary += try await pullRecipeTags(filters: f, topic: "recipe_tags:\(ownerId)", sharedHouseholdId: nil, tally: &tally)
        tally.auxiliary += try await pullCookingEvents(filters: f, topic: "cooking_events:\(ownerId)", sharedHouseholdId: nil, tally: &tally)
        tally.auxiliary += try await pullMulticookSessions(filters: f, topic: "multicook_sessions:\(ownerId)", sharedHouseholdId: nil, tally: &tally)
        tally.auxiliary += try await pullCollectionNotes(filters: f, topic: "collection_notes:\(ownerId)", sharedHouseholdId: nil, tally: &tally)
        tally.auxiliary += try await pullConversionRules(ownerId: ownerId, tally: &tally)
        tally.auxiliary += try await pullEmbeddings(filters: f, topic: "recipe_embeddings:\(ownerId)", tally: &tally)
    }

    // MARK: - Household

    private struct HouseholdContext {
        let householdId: String
        let coMemberIds: [String]
        var filters: [URLQueryItem] {
            [
                URLQueryItem(name: "household_id", value: "eq.\(householdId)"),
                URLQueryItem(name: "owner_id", value: "in.(\(coMemberIds.joined(separator: ",")))"),
            ]
        }
    }

    private func resolveHousehold(session: AuthSession, tally: inout PullTally) async throws -> HouseholdContext? {
        var household: HouseholdContext?
        if let householdId = session.householdId, !householdId.isEmpty {
            do {
                let coMemberIds = try await fetchSharingCoMemberIds(ownerId: session.userId, householdId: householdId)
                household = HouseholdContext(householdId: householdId, coMemberIds: coMemberIds)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                tally.warnings.append("Household membership could not be refreshed: \(error.localizedDescription)")
                return nil
            }
        }
        let sharing = household?.coMemberIds ?? []
        try repository.updateHouseholdSharingScope(ownerId: session.userId, householdId: household?.householdId, sharingOwnerIds: sharing)
        tally.removed += try repository.purgeUnreadableHouseholdContent(householdId: household?.householdId, sharingOwnerIds: sharing)
        if tally.removed > 0 { await searchEngine?.invalidateVectors() }
        return sharing.isEmpty ? nil : household
    }

    private func pullHousehold(ownerId: String, context ctx: HouseholdContext, tally: inout PullTally) async throws {
        let householdId = ctx.householdId

        let collectionTopic = "household_collections:\(ownerId):\(householdId)"
        let recipeTopic = "household_recipes:\(ownerId):\(householdId)"
        var snapshotDone = false
        let cursor = try repository.getSyncState(topic: recipeTopic)
        if cursor.highWaterTs.isEmpty && cursor.highWaterMark == 0 {
            do {
                let snap = try await pullFullSnapshot(
                    scope: "household",
                    householdId: householdId,
                    coMemberIds: ctx.coMemberIds,
                    sharedHouseholdId: householdId,
                    collectionTopic: collectionTopic,
                    recipeTopic: recipeTopic,
                    onMetaHydrated: nil
                )
                tally.collections += snap.collections
                tally.recipes += snap.recipes
                tally.bodies += snap.bodies
                tally.usedSnapshot = true
                tally.bytes += snap.bytes
                snapshotDone = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                tally.warnings.append("household snapshot failed; used keyset pull: \(error.localizedDescription)")
            }
        }
        if !snapshotDone {
            phase = .pullingHousehold
            meterPhase(TransferMeter.Phase.household)
            tally.collections += try await pullCollections(filters: ctx.filters, topic: collectionTopic, sharedHouseholdId: householdId, tally: &tally)
            tally.recipes += try await pullRecipes(filters: ctx.filters, topic: recipeTopic, tally: &tally)
        }

        meterPhase(TransferMeter.Phase.household)
        let suffix = "\(ownerId):\(householdId)"
        tally.auxiliary += try await pullRecipeTags(filters: ctx.filters, topic: "household_recipe_tags:\(suffix)", sharedHouseholdId: householdId, tally: &tally)
        tally.auxiliary += try await pullCookingEvents(filters: ctx.filters, topic: "household_cooking_events:\(suffix)", sharedHouseholdId: householdId, tally: &tally)
        tally.auxiliary += try await pullMulticookSessions(filters: ctx.filters, topic: "household_multicook_sessions:\(suffix)", sharedHouseholdId: householdId, tally: &tally)
        tally.auxiliary += try await pullCollectionNotes(filters: ctx.filters, topic: "household_collection_notes:\(suffix)", sharedHouseholdId: householdId, tally: &tally)
        tally.auxiliary += try await pullEmbeddings(filters: ctx.filters, topic: "household_embeddings:\(suffix)", tally: &tally)
    }

    private func fetchSharingCoMemberIds(ownerId: String, householdId: String) async throws -> [String] {
        let data = try await client.restSelect(table: "household_members", queryItems: [
            URLQueryItem(name: "select", value: "user_id,library_shared"),
            URLQueryItem(name: "household_id", value: "eq.\(householdId)"),
            URLQueryItem(name: "left_at", value: "is.null"),
        ])
        guard let rows = (try JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw SupabaseError.invalidResponse("household membership is not an array")
        }
        var sharing = Set<String>()
        var viewerIsActive = false
        for row in rows {
            guard let uid = row["user_id"] as? String, !uid.isEmpty, let shared = row["library_shared"] as? Bool else {
                throw SupabaseError.invalidResponse("Invalid household membership row")
            }
            if uid == ownerId {
                viewerIsActive = true
            } else if shared {
                sharing.insert(uid)
            }
        }
        // A token can still carry the old claim after the viewer was removed.
        return viewerIsActive ? sharing.sorted() : []
    }

    // MARK: - Delete Reconciliation

    private func reconcileIfDue(
        ownerId: String,
        household: HouseholdContext?,
        force: Bool,
        tally: inout PullTally
    ) async throws {
        let topic = "reconcile:\(ownerId)"
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let last = try repository.getSyncState(topic: topic).highWaterMark
        guard force || last > now || now - last >= reconcileIntervalMs else { return }

        phase = .reconcilingDeletes
        meterPhase(TransferMeter.Phase.reconcile)
        let own = [URLQueryItem(name: "owner_id", value: "eq.\(ownerId)")]
        var specs: [(ReconcileScope, String, String, [URLQueryItem], Bool)] = [
            (.ownCollections(ownerId: ownerId), "recipe_collections", "id", own, false),
            (.ownRecipes(ownerId: ownerId), "recipes", "id", own, false),
            (.ownRecipeTags(ownerId: ownerId), "recipe_tags", "id", own, false),
            (.ownCookingEvents(ownerId: ownerId), "cooking_events", "id", own, false),
            (.ownMulticookSessions(ownerId: ownerId), "multicook_sessions", "id", own, false),
            (.ownCollectionNotes(ownerId: ownerId), "collection_notes", "id", own, false),
            (.ownConversionRules(ownerId: ownerId), "conversion_rules", "id", own, false),
        ]
        if let household {
            let hh = household.householdId
            specs += [
                (.householdCollections(householdId: hh), "recipe_collections", "id", household.filters, true),
                (.householdRecipes(householdId: hh), "recipes", "id", household.filters, true),
                (.householdRecipeTags(householdId: hh), "recipe_tags", "id", household.filters, true),
                (.householdCookingEvents(householdId: hh), "cooking_events", "id", household.filters, true),
                (.householdMulticookSessions(householdId: hh), "multicook_sessions", "id", household.filters, true),
                (.householdCollectionNotes(householdId: hh), "collection_notes", "id", household.filters, true),
            ]
        }

        // Fast path: fetch all 7-13 exact counts in a single indexed RPC instead of
        // per-table `HEAD Prefer: count=exact` probes. Fall back cleanly if the server
        // doesn't expose `sync_entity_counts` yet.
        let batchedCounts: SupabaseClient.SyncEntityCounts?
        do {
            batchedCounts = try await client.syncEntityCounts(
                householdId: household?.householdId,
                coMemberIds: household?.coMemberIds ?? []
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            batchedCounts = nil
        }

        var allOk = true
        for (scope, table, idColumn, filters, isHousehold) in specs {
            let prefetched = isHousehold
                ? batchedCounts?.household?[table]
                : batchedCounts?.own[table]
            do {
                tally.removed += try await reconcile(
                    scope: scope,
                    table: table,
                    idColumn: idColumn,
                    filters: filters,
                    prefetchedServerCount: prefetched
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                allOk = false
                tally.warnings.append("delete reconciliation skipped for \(table): \(error.localizedDescription)")
            }
        }
        if allOk {
            try repository.saveSyncState(SyncStateRecord(topic: topic, highWaterMark: now))
        }
    }

    /// Cheap path: compare the server's exact row count with the local mirror. After an
    /// incremental pull local ⊇ server, so equal counts mean no zombies. Only on a
    /// mismatch do we page the server id set and drop locals missing from it.
    private func reconcile(
        scope: ReconcileScope,
        table: String,
        idColumn: String,
        filters: [URLQueryItem],
        prefetchedServerCount: Int?
    ) async throws -> Int {
        let serverCount: Int
        if let prefetchedServerCount {
            serverCount = prefetchedServerCount
        } else {
            serverCount = try await client.restCount(table: table, queryItems: filters)
        }
        let localCount = try repository.countLocalRows(scope)
        guard serverCount != localCount else { return 0 }

        var ids = Set<String>()
        var lastId = ""
        while true {
            var q = filters
            q.append(URLQueryItem(name: "select", value: idColumn))
            q.append(URLQueryItem(name: "order", value: "\(idColumn).asc"))
            q.append(URLQueryItem(name: "limit", value: String(Self.idPageSize)))
            if !lastId.isEmpty { q.append(URLQueryItem(name: idColumn, value: "gt.\(lastId)")) }
            let data = try await client.restSelect(table: table, queryItems: q)
            guard let rows = (try JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                throw SupabaseError.invalidResponse("id page for \(table) is not an array")
            }
            if rows.isEmpty { break }
            for row in rows {
                guard let id = row[idColumn] as? String, id > lastId, ids.insert(id).inserted else {
                    throw SupabaseError.invalidResponse("Invalid or unordered ID in \(table)")
                }
                lastId = id
            }
            if rows.count < Self.idPageSize && ids.count >= serverCount { break }
        }
        guard ids.count >= serverCount else {
            throw SupabaseError.invalidResponse("Incomplete ID list for \(table)")
        }
        return try repository.removeRowsMissingOnServer(scope, serverIds: ids)
    }

    // MARK: - Progressive 2-Stage Columnar MessagePack Snapshot

    private func pullFullSnapshot(
        scope: String,
        householdId: String?,
        coMemberIds: [String]?,
        sharedHouseholdId: String?,
        collectionTopic: String,
        recipeTopic: String,
        onMetaHydrated: (@Sendable () -> Void)?
    ) async throws -> (collections: Int, recipes: Int, bodies: Int, bytes: Int) {
        phase = .pullingSnapshotMeta
        meterPhase(scope == "household" ? TransferMeter.Phase.householdSnapshot : TransferMeter.Phase.snapshotMeta)
        var metaPayload: [String: Any] = ["stage": "meta", "scope": scope]
        if let householdId { metaPayload["householdId"] = householdId }
        if let coMemberIds { metaPayload["coMemberIds"] = coMemberIds }
        let metaBody = try JSONSerialization.data(withJSONObject: metaPayload)

        let metaData = try await client.invokeFunction("library-snapshot", jsonBody: metaBody)
        let metaMsg = try MessagePackCodec.decode(metaData)
        let colRows = try Self.snapshotRows(from: metaMsg, table: "collections")
        let recRows = try Self.snapshotRows(from: metaMsg, table: "recipes")

        let collections = colRows.compactMap { Self.collectionRecord(from: $0, sharedHouseholdId: sharedHouseholdId) }
        let (recipeCards, maxCursor) = Self.recipeCards(from: recRows)

        try repository.upsertCollectionsBatch(collections)
        try repository.upsertRecipeCardsBatch(recipeCards)
        transferMeter?.addRows(collections.count + recipeCards.count)

        // Progressive first-load: UI can render the library grid immediately.
        // (Cards without bodies are read-only until stage 2 lands — see RecipeRecord.isBodyLoaded.)
        onMetaHydrated?()

        // Stage 2: recipe bodies (ingredients + instructions JSONB)
        phase = .pullingSnapshotBodies
        if scope != "household" { meterPhase(TransferMeter.Phase.snapshotBodies) }
        var bodiesPayload: [String: Any] = ["stage": "bodies", "scope": scope]
        if let householdId { bodiesPayload["householdId"] = householdId }
        if let coMemberIds { bodiesPayload["coMemberIds"] = coMemberIds }
        let bodiesReqBody = try JSONSerialization.data(withJSONObject: bodiesPayload)

        let bodiesData = try await client.invokeFunction("library-snapshot", jsonBody: bodiesReqBody)
        let bodiesMsg = try MessagePackCodec.decode(bodiesData)
        let bodyRows = try Self.snapshotRows(from: bodiesMsg, table: "recipeBodies")
        let bodyUpdates = bodyRows.compactMap { Self.recipeBodyUpdate(from: $0) }
        try repository.updateRecipeBodiesBatch(bodyUpdates)
        transferMeter?.addRows(bodyUpdates.count)

        // Advance both keyset cursors so subsequent pulls are incremental.
        let colCursor = Self.maxCursor(colRows.map { ($0["updated_at"]?.stringValue ?? "", $0["id"]?.stringValue ?? "") })
        if let colCursor {
            try saveCursor(topic: collectionTopic, ts: colCursor.ts, id: colCursor.id)
        }
        if let maxCursor {
            try saveCursor(topic: recipeTopic, ts: maxCursor.ts, id: maxCursor.id)
        } else {
            // An empty snapshot has no row timestamp. In particular, generatedAt
            // is later than the read and could skip recipes inserted during it.
            try repository.saveSyncState(SyncStateRecord(topic: recipeTopic, highWaterMark: 1))
        }

        return (collections.count, recipeCards.count, bodyUpdates.count, metaData.count + bodiesData.count)
    }

    private static func snapshotRows(from envelope: MessagePackValue, table: String) throws -> [[String: MessagePackValue]] {
        guard let map = envelope.mapValue, map["schemaVersion"]?.intValue == 1,
              let columns = map[table]?.mapValue?["cols"]?.arrayValue,
              let rows = map[table]?.mapValue?["rows"]?.arrayValue,
              let data = ColumnarTable(from: map[table]),
              columns.count == data.cols.count, rows.count == data.rows.count,
              Set(data.cols).count == data.cols.count, data.rows.allSatisfy({ $0.count == data.cols.count })
        else {
            throw SupabaseError.invalidResponse("Invalid library-snapshot table \(table)")
        }
        let decoded = data.decodedRows()
        guard decoded.allSatisfy({ row in
            guard let id = row["id"]?.stringValue, !id.isEmpty else { return false }
            if table == "recipeBodies" {
                return row["ingredients"]?.arrayValue != nil && row["instructions"]?.arrayValue != nil
            }
            return row["updated_at"]?.stringValue.flatMap(parseTimestampMicros) != nil
        }) else {
            throw SupabaseError.invalidResponse("Invalid library-snapshot row in \(table)")
        }
        return decoded
    }

    // MARK: - Composite (updated_at, id) Keyset Pulls

    /// Pages `table` ordered by `(updated_at, idColumn)` strictly after the topic's cursor,
    /// applying each page before advancing (so a failed write resumes from the same point).
    /// Returns the number of rows fetched.
    private func keysetPull(
        table: String,
        filters: [URLQueryItem],
        topic: String,
        idColumn: String = "id",
        pageSize: Int = SyncEngine.keysetPageSize,
        tally: inout PullTally,
        apply: ([[String: Any]]) throws -> Void
    ) async throws -> Int {
        var state = try repository.getSyncState(topic: topic)
        var total = 0
        while true {
            var q = filters
            q.append(URLQueryItem(name: "select", value: "*"))
            q.append(URLQueryItem(name: "order", value: "updated_at.asc,\(idColumn).asc"))
            q.append(URLQueryItem(name: "limit", value: String(pageSize)))
            if !state.highWaterTs.isEmpty {
                let ts = Self.tsForFilter(state.highWaterTs)
                if !state.highWaterId.isEmpty {
                    q.append(URLQueryItem(
                        name: "or",
                        value: "(updated_at.gt.\(ts),and(updated_at.eq.\(ts),\(idColumn).gt.\(state.highWaterId)))"
                    ))
                } else {
                    q.append(URLQueryItem(name: "updated_at", value: "gte.\(ts)"))
                }
            }
            let data = try await client.restSelect(table: table, queryItems: q)
            tally.bytes += data.count
            guard let rows = (try JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                throw SupabaseError.invalidResponse("\(table) page is not an array")
            }
            if rows.isEmpty { break }
            guard let last = rows.last,
                  let ts = last["updated_at"] as? String, Self.parseTimestampMicros(ts) != nil,
                  let id = last[idColumn] as? String, !id.isEmpty
            else { throw SupabaseError.invalidResponse("Invalid cursor in \(table)") }
            if !state.highWaterTs.isEmpty {
                let order = Self.compareTimestamps(ts, state.highWaterTs)
                if order < 0 || (order == 0 && id <= state.highWaterId) { break }
            }
            try apply(rows)
            transferMeter?.addRows(rows.count)
            total += rows.count
            state = SyncStateRecord(topic: topic, highWaterMark: Self.parseTimestampMs(ts), highWaterTs: ts, highWaterId: id)
            try repository.saveSyncState(state)
            if rows.count < pageSize { break }
        }
        return total
    }

    private func saveCursor(topic: String, ts: String, id: String) throws {
        try repository.saveSyncState(SyncStateRecord(
            topic: topic,
            highWaterMark: Self.parseTimestampMs(ts),
            highWaterTs: ts,
            highWaterId: id
        ))
    }

    private func pullCollections(filters: [URLQueryItem], topic: String, sharedHouseholdId: String?, tally: inout PullTally) async throws -> Int {
        let repo = repository
        return try await keysetPull(table: "recipe_collections", filters: filters, topic: topic, tally: &tally) { rows in
            try repo.upsertCollectionsBatch(rows.compactMap { Self.collectionRecord(fromJSON: $0, sharedHouseholdId: sharedHouseholdId) })
        }
    }

    private func pullRecipes(filters: [URLQueryItem], topic: String, tally: inout PullTally) async throws -> Int {
        let repo = repository
        return try await keysetPull(table: "recipes", filters: filters, topic: topic, tally: &tally) { rows in
            try repo.upsertRecipeCardsBatch(rows.compactMap { Self.recipeRecord(fromJSON: $0) })
        }
    }

    private func pullRecipeTags(filters: [URLQueryItem], topic: String, sharedHouseholdId: String?, tally: inout PullTally) async throws -> Int {
        let repo = repository
        return try await keysetPull(table: "recipe_tags", filters: filters, topic: topic, tally: &tally) { rows in
            try repo.applyPulledRecipeTags(rows.compactMap { Self.recipeTagRecord(fromJSON: $0, sharedHouseholdId: sharedHouseholdId) })
        }
    }

    private func pullCookingEvents(filters: [URLQueryItem], topic: String, sharedHouseholdId: String?, tally: inout PullTally) async throws -> Int {
        let repo = repository
        return try await keysetPull(table: "cooking_events", filters: filters, topic: topic, tally: &tally) { rows in
            try repo.applyPulledCookingEvents(rows.compactMap { Self.cookingEventRecord(fromJSON: $0, sharedHouseholdId: sharedHouseholdId) })
        }
    }

    private func pullMulticookSessions(
        filters: [URLQueryItem],
        topic: String,
        sharedHouseholdId: String?,
        tally: inout PullTally
    ) async throws -> Int {
        let repo = repository
        return try await keysetPull(table: "multicook_sessions", filters: filters, topic: topic, tally: &tally) { rows in
            try repo.applyPulledMulticookSessions(rows.compactMap { Self.multicookSessionRecord(fromJSON: $0, sharedHouseholdId: sharedHouseholdId) })
        }
    }

    private func pullCollectionNotes(filters: [URLQueryItem], topic: String, sharedHouseholdId: String?, tally: inout PullTally) async throws -> Int {
        let repo = repository
        return try await keysetPull(table: "collection_notes", filters: filters, topic: topic, tally: &tally) { rows in
            try repo.applyPulledCollectionNotes(rows.compactMap { Self.collectionNoteRecord(fromJSON: $0, sharedHouseholdId: sharedHouseholdId) })
        }
    }

    private func pullConversionRules(ownerId: String, tally: inout PullTally) async throws -> Int {
        let repo = repository
        let f = [URLQueryItem(name: "owner_id", value: "eq.\(ownerId)")]
        return try await keysetPull(table: "conversion_rules", filters: f, topic: "conversion_rules:\(ownerId)", tally: &tally) { rows in
            try repo.applyPulledConversionRules(rows.compactMap { Self.conversionRuleRecord(fromJSON: $0) })
        }
    }

    private func pullEmbeddings(filters: [URLQueryItem], topic: String, tally: inout PullTally) async throws -> Int {
        let repo = repository
        return try await keysetPull(
            table: "recipe_embeddings",
            filters: filters,
            topic: topic,
            idColumn: "recipe_id",
            pageSize: Self.embeddingPageSize,
            tally: &tally
        ) { rows in
            try repo.upsertEmbeddingsBatch(rows.compactMap { Self.embeddingRecord(fromJSON: $0) })
        }
    }

    // MARK: - FIFO Outbox Push (with 25-item save_recipes_graph batching)

    /// Drains the outbox in FIFO order, stopping at the first failure (the failed entry
    /// stays at the head and is retried next cycle). Throws that failure.
    public func pushOutbox(ownerId: String) async throws -> Int {
        try await runSerially {
            let session = try await self.syncSession()
            guard session.userId == ownerId else { throw SupabaseError.unauthenticated }
            let result = await self.drainOutbox(ownerId: ownerId)
            if let error = result.error { throw error }
            return result.pushed
        }
    }

    private func drainOutbox(ownerId: String) async -> (pushed: Int, error: Error?) {
        var total = 0
        while !Task.isCancelled {
            let batch = await drainOutboxBatch(ownerId: ownerId)
            total += batch.pushed
            if let error = batch.error { return (total, error) }
            if batch.pushed == 0 { return (total, nil) }
        }
        return (total, CancellationError())
    }

    private func drainOutboxBatch(ownerId: String) async -> (pushed: Int, error: Error?) {
        let pending: [OutboxRecord]
        do {
            pending = try repository.listPendingOutbox()
        } catch {
            return (0, error)
        }
        guard !pending.isEmpty else { return (0, nil) }

        var pushed = 0
        var idx = 0
        while idx < pending.count {
            if Task.isCancelled { return (pushed, CancellationError()) }
            let entry = pending[idx]
            guard let id = entry.id, let kind = entry.typedKind else {
                idx += 1
                continue
            }

            // Coalesce contiguous `recipe_save` runs into chunks of 25 via `save_recipes_graph`.
            if kind == .recipeSave {
                var run: [OutboxRecord] = []
                while idx < pending.count, pending[idx].typedKind == .recipeSave, run.count < Self.recipeSaveChunkSize {
                    run.append(pending[idx])
                    idx += 1
                }
                do {
                    try await pushRecipeSaveBatch(run)
                    try Task.checkCancellation()
                    let ids = run.compactMap(\.id)
                    try repository.markOutboxDone(ids: ids)
                    pushed += ids.count
                } catch {
                    if !(error is CancellationError), let firstId = run.first?.id {
                        try? repository.markOutboxFailed(id: firstId, error: error.localizedDescription)
                    }
                    return (pushed, error)
                }
                continue
            }

            do {
                try await pushSingleEntry(entry, kind: kind, ownerId: ownerId)
                try Task.checkCancellation()
                try repository.markOutboxDone(id: id)
                pushed += 1
            } catch {
                if !(error is CancellationError) {
                    try? repository.markOutboxFailed(id: id, error: error.localizedDescription)
                }
                return (pushed, error)
            }
            idx += 1
        }
        return (pushed, nil)
    }

    private func pushRecipeSaveBatch(_ run: [OutboxRecord]) async throws {
        var graphRecords: [RecipeRecord] = []
        for entry in run {
            guard var rec = try repository.fetchRecipeRecord(id: entry.entityId), !rec.deleted else { continue }
            // An earlier save can precede creation of the move destination and
            // can have dependent writes (e.g. a tag) before the move is replayed.
            rec.collectionId = entry.collectionId ?? rec.collectionId
            let starred = try entry.id.flatMap { try repository.pendingRecipeStarred(outboxId: $0) }
            if let starred {
                try await saveRecipesGraph(graphRecords)
                graphRecords.removeAll()
                let body = try JSONSerialization.data(withJSONObject: ["starred": starred])
                try await client.restUpdate(table: "recipes", filterQuery: [URLQueryItem(name: "id", value: "eq.\(rec.id)")], jsonBody: body)
            } else if !rec.isBodyLoaded {
                // A library move or title rename can be queued before the body
                // download. Replay the card-level fields without sending empty
                // ingredients and instructions.
                try await saveRecipesGraph(graphRecords)
                graphRecords.removeAll()
                let body = try JSONSerialization.data(withJSONObject: [
                    "collection_id": rec.collectionId,
                    "sort_order": rec.sortOrder,
                    "starred": rec.starred,
                    "title": rec.title,
                ])
                try await client.restUpdate(table: "recipes", filterQuery: [URLQueryItem(name: "id", value: "eq.\(rec.id)")], jsonBody: body)
                continue
            } else {
                graphRecords.append(rec)
            }
        }
        try await saveRecipesGraph(graphRecords)
    }

    private func saveRecipesGraph(_ records: [RecipeRecord]) async throws {
        guard !records.isEmpty else { return }
        let items = records.map { ["recipe": Self.recipeRPCPayload($0)] }
        let rpcBody = try JSONSerialization.data(withJSONObject: ["p_recipes": items])
        try await client.rpc("save_recipes_graph", jsonBody: rpcBody)
    }

    private func pushSingleEntry(_ entry: OutboxRecord, kind: OutboxKind, ownerId: String) async throws {
        switch kind {
        case .collectionSave:
            guard let rec = try repository.fetchCollectionRecord(id: entry.entityId) else { return }
            // Every column is sent (nil → JSON null): a merge-duplicates upsert only
            // touches columns present in the payload, so omitting a cleared field
            // would leave the old server value in place.
            let payload: [String: Any] = [
                "id": rec.id,
                "owner_id": ownerId,
                "title": rec.title,
                "source_type": rec.sourceType,
                "is_public": rec.isPublic,
                "author": Self.orNull(rec.author),
                "isbn": Self.orNull(rec.isbn),
                "publisher": Self.orNull(rec.publisher),
                "publication_year": Self.orNull(rec.publicationYear),
                "description": Self.orNull(rec.description),
                "notes": Self.orNull(rec.notes),
                "source_url": Self.orNull(rec.sourceUrl),
                "date_accessed": Self.orNull(rec.dateAccessed),
                "site_name": Self.orNull(rec.siteName),
                "forked_from": Self.orNull(rec.forkedFrom),
                "cover_image_path": Self.orNull(rec.coverImagePath),
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            try await client.restUpsert(table: "recipe_collections", jsonBody: body, onConflict: "id")

        case .collectionDelete:
            try await client.restDelete(table: "recipe_collections", filterQuery: [URLQueryItem(name: "id", value: "eq.\(entry.entityId)")])

        case .recipeSave:
            try await pushRecipeSaveBatch([entry])

        case .recipeDelete:
            try await client.restDelete(table: "recipes", filterQuery: [URLQueryItem(name: "id", value: "eq.\(entry.entityId)")])

        case .recipeReorder:
            guard let rec = try repository.fetchRecipeRecord(id: entry.entityId), !rec.deleted,
                  entry.collectionId == nil || entry.collectionId == rec.collectionId else { return }
            let body = try JSONSerialization.data(withJSONObject: ["sort_order": rec.sortOrder])
            try await client.restUpdate(table: "recipes", filterQuery: [URLQueryItem(name: "id", value: "eq.\(rec.id)")], jsonBody: body)

        case .conversionRuleDelete:
            let rpcBody = try JSONSerialization.data(withJSONObject: ["p_id": entry.entityId])
            try await client.rpc("house_conversion_delete", jsonBody: rpcBody)

        case .cookingEventDelete:
            try await client.restDelete(table: "cooking_events", filterQuery: [URLQueryItem(name: "id", value: "eq.\(entry.entityId)")])

        case .recipeTagDelete:
            try await client.restDelete(table: "recipe_tags", filterQuery: [URLQueryItem(name: "id", value: "eq.\(entry.entityId)")])

        case .collectionNoteDelete:
            try await client.restDelete(table: "collection_notes", filterQuery: [URLQueryItem(name: "id", value: "eq.\(entry.entityId)")])

        case .multicookSessionDelete:
            try await client.restDelete(table: "multicook_sessions", filterQuery: [URLQueryItem(name: "id", value: "eq.\(entry.entityId)")])

        case .conversionRuleSave:
            let rules = try repository.listHouseConversionRules(ownerId: ownerId)
            guard let rule = rules.first(where: { $0.id == entry.entityId }) else { return }
            let params: [String: Any] = [
                "p_id": rule.id,
                "p_from_unit": rule.fromUnit,
                "p_to_unit": rule.toUnit,
                "p_factor": rule.factor,
                "p_ingredient_name": Self.orNull(rule.ingredientName),
                "p_notes": Self.orNull(rule.notes),
            ]
            let rpcBody = try JSONSerialization.data(withJSONObject: params)
            try await client.rpc("house_conversion_upsert", jsonBody: rpcBody)

        case .cookingEventSave:
            let rec = try await repository.database.writer.read { db in
                try CookingEventRecord.fetchOne(db, key: entry.entityId)
            }
            guard let rec, rec.ownerId == ownerId else { return }
            let payload: [String: Any] = [
                "id": rec.id,
                "owner_id": ownerId,
                "status": rec.status,
                "event_date": rec.eventDate,
                "adjustments": Self.parseJSONValue(rec.adjustments) ?? [],
                "photo_paths": Self.parseJSONValue(rec.photoPaths) ?? [],
                "recipe_id": Self.orNull(rec.recipeId),
                "occasion_category": Self.orNull(rec.occasionCategory),
                "meal_slot": Self.orNull(rec.mealSlot),
                "occasion_note": Self.orNull(rec.occasionNote),
                "notes": Self.orNull(rec.notes),
                "recipe_snapshot": rec.recipeSnapshot.flatMap { Self.parseJSONValue($0) } ?? NSNull(),
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            try await client.restUpsert(table: "cooking_events", jsonBody: body, onConflict: "id")

        case .multicookSessionSave:
            let rec = try await repository.database.writer.read { db in
                try MulticookSessionRecord.fetchOne(db, key: entry.entityId)
            }
            guard let rec, rec.ownerId == ownerId else { return }
            let payload: [String: Any] = [
                "id": rec.id,
                "owner_id": ownerId,
                "title": rec.title,
                "status": rec.status,
                "planned_date": Self.orNull(rec.plannedDate),
                "meal_slot": Self.orNull(rec.mealSlot),
                "target_serve_time": Self.orNull(rec.targetServeTime),
                "notes": Self.orNull(rec.notes),
                "recipes": Self.parseJSONValue(rec.recipes) ?? [],
                "progress_state": Self.parseJSONValue(rec.progressState) ?? [:],
                "ai_plan": rec.aiPlan.flatMap { Self.parseJSONValue($0) } ?? NSNull(),
                "ai_plan_fingerprint": Self.orNull(rec.aiPlanFingerprint),
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            try await client.restUpsert(table: "multicook_sessions", jsonBody: body, onConflict: "id")

        case .recipeTagSave:
            let tag = try await repository.database.writer.read { db in
                try RecipeTagRecord.fetchOne(db, key: entry.entityId)
            }
            guard let tag, tag.ownerId == ownerId else { return }
            try await pushTag(tag)

        case .collectionNoteSave:
            let noteRec = try await repository.database.writer.read { db in
                try CollectionNoteRecord.fetchOne(db, key: entry.entityId)
            }
            guard let n = noteRec else { return }
            let payload: [String: Any] = [
                "id": n.id,
                "owner_id": ownerId,
                "title": n.title,
                "body": n.body,
                "sort_order": n.sortOrder,
                "collection_id": Self.orNull(entry.collectionId),
                "source_image_text": Self.orNull(n.sourceImageText),
                "page_numbers": Self.parseJSONValue(n.pageNumbers) ?? [],
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            try await client.restUpsert(table: "collection_notes", jsonBody: body, onConflict: "id")

        case .embeddingPush:
            let embRec = try await repository.database.writer.read { db in
                try RecipeEmbeddingRecord.fetchOne(db, key: entry.entityId)
            }
            guard let emb = embRec else { return }
            let rpcBody = try JSONSerialization.data(withJSONObject: [
                "p_recipe_id": emb.recipeId,
                "p_text_hash": emb.textHash,
                "p_embedding": emb.vector.map { Double($0) },
                "p_model": emb.model,
            ])
            try await client.rpc("embed_upsert_client", jsonBody: rpcBody)

        case .importBatchInsert, .importBatchUpdate, .importItemInsert, .importItemUpdate:
            // Import batch/item push handled directly on upload via dedicated import service.
            return
        }
    }

    private func pushTag(_ tag: RecipeTagRecord) async throws {
        struct TagIdentity: Decodable { let id: String }
        let body = try JSONSerialization.data(withJSONObject: [
            "id": tag.id, "owner_id": tag.ownerId, "recipe_id": tag.recipeId, "label": tag.label,
        ])
        let url = SupabaseClient.restURL(
            base: client.config.url, path: "rest/v1/recipe_tags",
            queryItems: [URLQueryItem(name: "on_conflict", value: "owner_id,recipe_id,label")]
        )
        // Preserve the primary key of an existing tag created on another device.
        let response = try await client.send(
            method: "POST", url: url, extraHeaders: ["Prefer": "resolution=ignore-duplicates,return=representation"],
            body: body, requireAuth: true
        )
        var rows = try JSONDecoder().decode([TagIdentity].self, from: response.body)
        if rows.isEmpty {
            let data = try await client.restSelect(table: "recipe_tags", queryItems: [
                URLQueryItem(name: "select", value: "id"),
                URLQueryItem(name: "owner_id", value: "eq.\(tag.ownerId)"),
                URLQueryItem(name: "recipe_id", value: "eq.\(tag.recipeId)"),
                URLQueryItem(name: "label", value: "eq.\(tag.label)"),
            ])
            rows = try JSONDecoder().decode([TagIdentity].self, from: data)
        }
        guard rows.count == 1, let id = rows.first?.id, !id.isEmpty else {
            throw SupabaseError.invalidResponse("Could not resolve the saved recipe tag")
        }
        try repository.adoptServerTagId(localId: tag.id, serverId: id)
    }

    // MARK: - Wire Payload Mapping

    private static func orNull(_ v: Any?) -> Any { v ?? NSNull() }

    /// `save_recipes_graph` reads items via `jsonb_populate_recordset`, so an omitted key
    /// already lands as NULL (clearing works). Must only be called with a loaded body.
    private static func recipeRPCPayload(_ rec: RecipeRecord) -> [String: Any] {
        var payload: [String: Any] = [
            "id": rec.id,
            "collection_id": rec.collectionId,
            "title": rec.title,
            "sort_order": rec.sortOrder,
            "starred": rec.starred,
            "ingredients": parseJSONValue(rec.ingredients) ?? [],
            "instructions": parseJSONValue(rec.instructions) ?? [],
        ]
        if let v = rec.servingsAmount { payload["servings_amount"] = v }
        if let v = rec.servingsDescription { payload["servings_description"] = v }
        if let v = rec.servingsAmountMax { payload["servings_amount_max"] = v }
        if let v = rec.notes { payload["notes"] = v }
        if let v = rec.parentRecipeId { payload["parent_recipe_id"] = v }
        if let v = rec.description { payload["description"] = v }
        if let v = rec.timeEstimate { payload["time_estimate"] = v }
        if let v = parseJSONValue(rec.equipment) { payload["equipment"] = v }
        if let v = rec.bookTitle { payload["book_title"] = v }
        if let v = parseJSONValue(rec.pageNumbers) { payload["page_numbers"] = v }
        if let v = rec.sourceImageText { payload["source_image_text"] = v }
        if let v = rec.sourceUrl { payload["source_url"] = v }
        if let v = rec.coverImagePath { payload["cover_image_path"] = v }
        return payload
    }

    private static func collectionRecord(from row: [String: MessagePackValue], sharedHouseholdId: String?) -> CollectionRecord? {
        guard let id = row["id"]?.stringValue, !id.isEmpty else { return nil }
        return CollectionRecord(
            id: id,
            ownerId: row["owner_id"]?.stringValue ?? "",
            title: row["title"]?.stringValue ?? "",
            sourceType: row["source_type"]?.stringValue ?? "PERSONAL",
            author: row["author"]?.stringValue,
            isbn: row["isbn"]?.stringValue,
            publisher: row["publisher"]?.stringValue,
            publicationYear: row["publication_year"]?.intValue,
            description: row["description"]?.stringValue,
            notes: row["notes"]?.stringValue,
            sourceUrl: row["source_url"]?.stringValue,
            dateAccessed: row["date_accessed"]?.stringValue,
            siteName: row["site_name"]?.stringValue,
            isPublic: row["is_public"]?.boolValue ?? false,
            forkedFrom: row["forked_from"]?.stringValue,
            coverImagePath: row["cover_image_path"]?.stringValue,
            moderationState: row["moderation_state"]?.stringValue ?? "ACTIVE",
            moderationReason: row["moderation_reason"]?.stringValue,
            sharedWithHouseholdId: sharedHouseholdId,
            updatedAt: parseTimestampMs(row["updated_at"]?.stringValue),
            deleted: false
        )
    }

    private static func recipeCards(from rows: [[String: MessagePackValue]]) -> ([RecipeRecord], (ts: String, id: String)?) {
        var out: [RecipeRecord] = []
        out.reserveCapacity(rows.count)
        var maxTs = ""
        var maxId = ""

        for row in rows {
            guard let id = row["id"]?.stringValue, !id.isEmpty else { continue }
            let ts = row["updated_at"]?.stringValue ?? ""
            let cmp = maxTs.isEmpty ? 1 : compareTimestamps(ts, maxTs)
            if !ts.isEmpty && (cmp > 0 || (cmp == 0 && id > maxId)) {
                maxTs = ts
                maxId = id
            }
            out.append(RecipeRecord(
                id: id,
                collectionId: row["collection_id"]?.stringValue ?? "",
                title: row["title"]?.stringValue ?? "",
                servingsAmount: row["servings_amount"]?.doubleValue,
                servingsDescription: row["servings_description"]?.stringValue,
                servingsAmountMax: row["servings_amount_max"]?.doubleValue,
                sortOrder: row["sort_order"]?.intValue ?? 0,
                notes: row["notes"]?.stringValue,
                parentRecipeId: row["parent_recipe_id"]?.stringValue,
                description: row["description"]?.stringValue,
                timeEstimate: row["time_estimate"]?.stringValue,
                equipment: row["equipment"]?.toJSONString(),
                bookTitle: row["book_title"]?.stringValue,
                pageNumbers: row["page_numbers"]?.toJSONString(),
                sourceImageText: row["source_image_text"]?.stringValue,
                sourceUrl: row["source_url"]?.stringValue,
                starred: row["starred"]?.boolValue ?? false,
                coverImagePath: row["cover_image_path"]?.stringValue,
                hasContent: row["has_content"]?.boolValue ?? false,
                ingredients: nil,
                instructions: nil,
                ingredientsText: "",
                updatedAt: parseTimestampMs(ts),
                deleted: false
            ))
        }
        return (out, maxTs.isEmpty ? nil : (maxTs, maxId))
    }

    private static func recipeBodyUpdate(from row: [String: MessagePackValue]) -> RecipeBodyUpdate? {
        guard let id = row["id"]?.stringValue, !id.isEmpty else { return nil }
        let ingJson = row["ingredients"]?.toJSONString() ?? "[]"
        let instJson = row["instructions"]?.toJSONString() ?? "[]"
        let ingredients = RecipeJSONCodec.decodeIngredients(from: ingJson)
        let instructions = RecipeJSONCodec.decodeInstructions(from: instJson)
        let searchText = ingredients
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return RecipeBodyUpdate(
            id: id,
            ingredientsJson: ingJson,
            instructionsJson: instJson,
            ingredientsText: searchText,
            hasContent: !ingredients.isEmpty || !instructions.isEmpty
        )
    }

    private static func collectionRecord(fromJSON row: [String: Any], sharedHouseholdId: String?) -> CollectionRecord? {
        guard let id = row["id"] as? String, !id.isEmpty else { return nil }
        return CollectionRecord(
            id: id,
            ownerId: (row["owner_id"] as? String) ?? "",
            title: (row["title"] as? String) ?? "",
            sourceType: (row["source_type"] as? String) ?? "PERSONAL",
            author: row["author"] as? String,
            isbn: row["isbn"] as? String,
            publisher: row["publisher"] as? String,
            publicationYear: intValue(row["publication_year"]),
            description: row["description"] as? String,
            notes: row["notes"] as? String,
            sourceUrl: row["source_url"] as? String,
            dateAccessed: row["date_accessed"] as? String,
            siteName: row["site_name"] as? String,
            isPublic: (row["is_public"] as? Bool) ?? false,
            forkedFrom: row["forked_from"] as? String,
            coverImagePath: row["cover_image_path"] as? String,
            moderationState: (row["moderation_state"] as? String) ?? "ACTIVE",
            moderationReason: row["moderation_reason"] as? String,
            sharedWithHouseholdId: sharedHouseholdId,
            updatedAt: parseTimestampMs(row["updated_at"] as? String),
            deleted: false
        )
    }

    private static func recipeRecord(fromJSON row: [String: Any]) -> RecipeRecord? {
        guard let id = row["id"] as? String, !id.isEmpty else { return nil }
        let ingJson = stringifyJSONField(row["ingredients"]) ?? "[]"
        let instJson = stringifyJSONField(row["instructions"]) ?? "[]"
        let ingredients = RecipeJSONCodec.decodeIngredients(from: ingJson)
        let instructions = RecipeJSONCodec.decodeInstructions(from: instJson)
        let searchText = ingredients
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        return RecipeRecord(
            id: id,
            collectionId: (row["collection_id"] as? String) ?? "",
            title: (row["title"] as? String) ?? "",
            servingsAmount: doubleValue(row["servings_amount"]),
            servingsDescription: row["servings_description"] as? String,
            servingsAmountMax: doubleValue(row["servings_amount_max"]),
            sortOrder: intValue(row["sort_order"]) ?? 0,
            notes: row["notes"] as? String,
            parentRecipeId: row["parent_recipe_id"] as? String,
            description: row["description"] as? String,
            timeEstimate: row["time_estimate"] as? String,
            equipment: stringifyJSONField(row["equipment"]),
            bookTitle: row["book_title"] as? String,
            pageNumbers: stringifyJSONField(row["page_numbers"]),
            sourceImageText: row["source_image_text"] as? String,
            sourceUrl: row["source_url"] as? String,
            starred: (row["starred"] as? Bool) ?? false,
            coverImagePath: row["cover_image_path"] as? String,
            hasContent: (row["has_content"] as? Bool) ?? (!ingredients.isEmpty || !instructions.isEmpty),
            ingredients: ingJson,
            instructions: instJson,
            ingredientsText: searchText,
            updatedAt: parseTimestampMs(row["updated_at"] as? String),
            deleted: false
        )
    }

    private static func maxCursor(_ pairs: [(String, String)]) -> (ts: String, id: String)? {
        var best: (ts: String, id: String)?
        for (ts, id) in pairs where !ts.isEmpty && !id.isEmpty {
            if let b = best {
                let cmp = compareTimestamps(ts, b.ts)
                if cmp > 0 || (cmp == 0 && id > b.id) { best = (ts, id) }
            } else {
                best = (ts, id)
            }
        }
        return best
    }

    /// Orders two server timestamps by instant (falls back to string order when unparseable).
    private static func compareTimestamps(_ a: String, _ b: String) -> Int {
        if let ma = parseTimestampMicros(a), let mb = parseTimestampMicros(b) {
            return ma == mb ? 0 : (ma < mb ? -1 : 1)
        }
        return a == b ? 0 : (a < b ? -1 : 1)
    }

    private static func recipeTagRecord(fromJSON row: [String: Any], sharedHouseholdId: String?) -> RecipeTagRecord? {
        guard let id = row["id"] as? String, let recipeId = row["recipe_id"] as? String else { return nil }
        return RecipeTagRecord(
            id: id,
            ownerId: (row["owner_id"] as? String) ?? "",
            recipeId: recipeId,
            label: (row["label"] as? String) ?? "",
            sharedWithHouseholdId: sharedHouseholdId,
            updatedAt: parseTimestampMs(row["updated_at"] as? String)
        )
    }

    private static func multicookSessionRecord(fromJSON row: [String: Any], sharedHouseholdId: String?) -> MulticookSessionRecord? {
        guard let id = row["id"] as? String else { return nil }
        return MulticookSessionRecord(
            id: id,
            ownerId: (row["owner_id"] as? String) ?? "",
            title: (row["title"] as? String) ?? "",
            status: (row["status"] as? String) ?? "ACTIVE",
            plannedDate: row["planned_date"] as? String,
            mealSlot: row["meal_slot"] as? String,
            targetServeTime: row["target_serve_time"] as? String,
            notes: row["notes"] as? String,
            recipes: stringifyJSONField(row["recipes"]) ?? "[]",
            progressState: stringifyJSONField(row["progress_state"]) ?? "{}",
            aiPlan: stringifyJSONField(row["ai_plan"]),
            aiPlanFingerprint: row["ai_plan_fingerprint"] as? String,
            sharedWithHouseholdId: sharedHouseholdId,
            updatedAt: parseTimestampMs(row["updated_at"] as? String)
        )
    }

    private static func cookingEventRecord(fromJSON row: [String: Any], sharedHouseholdId: String?) -> CookingEventRecord? {
        guard let id = row["id"] as? String else { return nil }
        return CookingEventRecord(
            id: id,
            ownerId: (row["owner_id"] as? String) ?? "",
            recipeId: row["recipe_id"] as? String,
            status: (row["status"] as? String) ?? "PLANNED",
            eventDate: (row["event_date"] as? String) ?? "",
            occasionCategory: row["occasion_category"] as? String,
            mealSlot: row["meal_slot"] as? String,
            occasionNote: row["occasion_note"] as? String,
            notes: row["notes"] as? String,
            adjustments: stringifyJSONField(row["adjustments"]) ?? "[]",
            recipeSnapshot: stringifyJSONField(row["recipe_snapshot"]),
            photoPaths: stringifyJSONField(row["photo_paths"]) ?? "[]",
            sharedWithHouseholdId: sharedHouseholdId,
            updatedAt: parseTimestampMs(row["updated_at"] as? String)
        )
    }

    private static func collectionNoteRecord(fromJSON row: [String: Any], sharedHouseholdId: String?) -> CollectionNoteRecord? {
        guard let id = row["id"] as? String else { return nil }
        return CollectionNoteRecord(
            id: id,
            collectionId: row["collection_id"] as? String,
            ownerId: (row["owner_id"] as? String) ?? "",
            importItemId: row["import_item_id"] as? String,
            title: (row["title"] as? String) ?? "",
            body: (row["body"] as? String) ?? "",
            sourceImageText: row["source_image_text"] as? String,
            pageNumbers: stringifyJSONField(row["page_numbers"]) ?? "[]",
            sortOrder: intValue(row["sort_order"]) ?? 0,
            sharedWithHouseholdId: sharedHouseholdId,
            updatedAt: parseTimestampMs(row["updated_at"] as? String)
        )
    }

    private static func conversionRuleRecord(fromJSON row: [String: Any]) -> ConversionRuleRecord? {
        guard let id = row["id"] as? String,
              let from = row["from_unit"] as? String,
              let to = row["to_unit"] as? String,
              let factor = doubleValue(row["factor"])
        else { return nil }
        return ConversionRuleRecord(
            id: id,
            ownerId: (row["owner_id"] as? String) ?? "",
            recipeId: row["recipe_id"] as? String,
            fromUnit: from,
            toUnit: to,
            factor: factor,
            ingredientName: row["ingredient_name"] as? String,
            notes: row["notes"] as? String,
            priority: (row["priority"] as? String) ?? "HOUSE",
            updatedAt: parseTimestampMs(row["updated_at"] as? String)
        )
    }

    private static func embeddingRecord(fromJSON row: [String: Any]) -> RecipeEmbeddingRecord? {
        guard let recipeId = row["recipe_id"] as? String,
              let vector = decodeVector(row["embedding"]), !vector.isEmpty
        else { return nil }
        return RecipeEmbeddingRecord(
            recipeId: recipeId,
            vector: vector,
            textHash: (row["text_hash"] as? String) ?? "",
            model: (row["model"] as? String) ?? EmbeddingModel.storedModel,
            updatedAt: parseTimestampMs(row["updated_at"] as? String)
        )
    }

    /// pgvector arrives from PostgREST as its text form (`"[0.1,0.2,…]"`) or a JSON array.
    static func decodeVector(_ raw: Any?) -> [Float]? {
        if let arr = raw as? [Any] {
            let floats = arr.compactMap { doubleValue($0).map(Float.init) }
            return floats.count == arr.count ? floats : nil
        }
        guard let s = raw as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: CharacterSet(charactersIn: "[] \n\t"))
        guard !trimmed.isEmpty else { return nil }
        var out: [Float] = []
        for part in trimmed.split(separator: ",") {
            guard let f = Float(part.trimmingCharacters(in: .whitespaces)) else { return nil }
            out.append(f)
        }
        return out
    }

    /// JSON numbers decode as `Int` or `Double` depending on platform/literal; accept both
    /// (and numeric strings, e.g. Postgres `numeric`).
    static func doubleValue(_ v: Any?) -> Double? {
        switch v {
        case let d as Double: d
        case let i as Int: Double(i)
        case let n as NSNumber: n.doubleValue
        case let s as String: Double(s)
        default: nil
        }
    }

    static func intValue(_ v: Any?) -> Int? {
        switch v {
        case let i as Int: i
        case let d as Double: Int(exactly: d)
        case let n as NSNumber: n.intValue
        default: nil
        }
    }

    private static func stringifyJSONField(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let s = value as? String { return s }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func parseJSONValue(_ raw: String?) -> Any? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// PostgREST filter value for a stored cursor timestamp. Postgres compares by instant,
    /// so `+00:00` → `Z` is semantically identical and avoids `+` in the query string
    /// (which `SupabaseClient.restURL` also escapes, for non-UTC offsets).
    static func tsForFilter(_ ts: String) -> String {
        ts.hasSuffix("+00:00") ? String(ts.dropLast(6)) + "Z" : ts
    }

    public static func parseTimestampMs(_ iso: String?) -> Int64 {
        guard let iso, let micros = parseTimestampMicros(iso) else { return 0 }
        return micros >= 0 ? micros / 1000 : -((-micros + 999) / 1000)
    }

    /// Parses Postgres/ISO-8601 timestamps without Foundation formatters (whose
    /// fractional-second support differs between Darwin and swift-corelibs):
    /// `YYYY-MM-DD[T| ]HH:MM[:SS[.ffffff]][Z|±HH[:MM]|±HHMM]`, any number of fraction digits.
    /// Returns microseconds since the Unix epoch.
    public static func parseTimestampMicros(_ s: String) -> Int64? {
        let b = Array(s.utf8)
        var i = 0
        func digits(_ n: Int) -> Int? {
            guard i + n <= b.count else { return nil }
            var v = 0
            for k in 0..<n {
                let c = b[i + k]
                guard c >= 48 && c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            i += n
            return v
        }
        func expect(_ c: UInt8) -> Bool {
            guard i < b.count, b[i] == c else { return false }
            i += 1
            return true
        }
        guard let year = digits(4), expect(45), let month = digits(2), expect(45), let day = digits(2) else { return nil }
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        var hour = 0, minute = 0, second = 0
        var fracMicros: Int64 = 0
        if i < b.count, b[i] == 84 || b[i] == 116 || b[i] == 32 { // T, t, space
            i += 1
            guard let h = digits(2), expect(58), let m = digits(2) else { return nil }
            hour = h
            minute = m
            if expect(58) {
                guard let sec = digits(2) else { return nil }
                second = sec
                if expect(46) {
                    var scale: Int64 = 100_000
                    var any = false
                    while i < b.count, b[i] >= 48 && b[i] <= 57 {
                        fracMicros += Int64(b[i] - 48) * scale
                        scale /= 10
                        i += 1
                        any = true
                    }
                    guard any else { return nil }
                }
            }
        }
        guard hour <= 24, minute <= 59, second <= 60 else { return nil }
        var offsetSeconds = 0
        if i < b.count {
            if b[i] == 90 || b[i] == 122 { // Z, z
                i += 1
            } else if b[i] == 43 || b[i] == 45 { // +, -
                let sign = b[i] == 45 ? -1 : 1
                i += 1
                guard let oh = digits(2) else { return nil }
                var om = 0
                if expect(58) {
                    guard let m = digits(2) else { return nil }
                    om = m
                } else if let m = digits(2) {
                    om = m
                }
                offsetSeconds = sign * (oh * 3600 + om * 60)
            } else {
                return nil
            }
        }
        guard i == b.count else { return nil }

        // Days from civil (Howard Hinnant's algorithm), proleptic Gregorian.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = Int64(era * 146_097 + doe - 719_468)
        let secs = days * 86_400 + Int64(hour * 3600 + minute * 60 + second) - Int64(offsetSeconds)
        return secs * 1_000_000 + fracMicros
    }
}
