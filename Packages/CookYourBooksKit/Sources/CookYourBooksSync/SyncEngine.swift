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
}

public enum SyncPhase: String, Sendable {
    case idle
    case pushingOutbox
    case pullingSnapshotMeta
    case pullingSnapshotBodies
    case pullingIncremental
    case pullingHousehold
    case completed
    case failed
}

/// High-performance Swift sync engine matching the Supabase wire protocol.
///
/// Replaces the 4,000-line cr-sqlite/IndexedDB web sync engine with:
/// - Progressive 2-stage `library-snapshot` (columnar MessagePack: `meta` -> `bodies`)
/// - Composite `(updated_at, id)` keyset incremental pulls (immune to shared-timestamp loops)
/// - Transactional FIFO outbox pusher batching 25 recipes per `save_recipes_graph` RPC
/// - Zero CRDT / CRR suppression overhead
public actor SyncEngine {
    public static let recipeSaveChunkSize = 25
    public static let keysetPageSize = 500

    private let client: SupabaseClient
    private let repository: LibraryRepository
    private let searchEngine: HybridSearchEngine?
    public private(set) var phase: SyncPhase = .idle

    public init(
        client: SupabaseClient,
        repository: LibraryRepository,
        searchEngine: HybridSearchEngine? = nil
    ) {
        self.client = client
        self.repository = repository
        self.searchEngine = searchEngine
    }

    /// Execute one full sync cycle: prune tombstones -> drain outbox -> pull own -> pull household.
    public func syncNow(
        onMetaHydrated: (@Sendable () -> Void)? = nil
    ) async throws -> SyncCycleReport {
        guard let session = await client.session else {
            throw SupabaseError.unauthenticated
        }
        let ownerId = session.userId
        let start = ContinuousClock.now

        try repository.pruneDeleteTombstones()

        // 1. Drain local outbox first so pending edits land before pulling.
        phase = .pushingOutbox
        let pushed = try await pushOutbox(ownerId: ownerId)

        // 2. Pull own library: first-load snapshot if no recipe cursor yet, else incremental keyset.
        let ownRecipeTopic = "recipes:\(ownerId)"
        let cursor = try repository.getSyncState(topic: ownRecipeTopic)

        var usedSnapshot = false
        var collectionsPulled = 0
        var recipesPulled = 0
        var bodiesPulled = 0
        var bytesPulled = 0

        if cursor.highWaterTs.isEmpty {
            do {
                let snap = try await pullFullSnapshot(
                    scope: "own",
                    ownerId: ownerId,
                    householdId: nil,
                    coMemberIds: nil,
                    recipeTopic: ownRecipeTopic,
                    onMetaHydrated: onMetaHydrated
                )
                usedSnapshot = true
                collectionsPulled += snap.collections
                recipesPulled += snap.recipes
                bodiesPulled += snap.bodies
                bytesPulled += snap.bytes
            } catch {
                // Automatic fallback to paginated keyset pull (matches web sync contract).
                let fallback = try await pullIncrementalOwn(ownerId: ownerId, recipeTopic: ownRecipeTopic)
                collectionsPulled += fallback.collections
                recipesPulled += fallback.recipes
                bytesPulled += fallback.bytes
                onMetaHydrated?()
            }
        } else {
            phase = .pullingIncremental
            let inc = try await pullIncrementalOwn(ownerId: ownerId, recipeTopic: ownRecipeTopic)
            collectionsPulled += inc.collections
            recipesPulled += inc.recipes
            bytesPulled += inc.bytes
            onMetaHydrated?()
        }

        // 3. Household shared content (when user's JWT carries a `household_id` claim).
        if let householdId = session.householdId, !householdId.isEmpty {
            phase = .pullingHousehold
            let hhTopic = "household_recipes:\(ownerId):\(householdId)"
            let hhCursor = try repository.getSyncState(topic: hhTopic)
            if hhCursor.highWaterTs.isEmpty {
                if let snap = try? await pullFullSnapshot(
                    scope: "household",
                    ownerId: ownerId,
                    householdId: householdId,
                    coMemberIds: nil,
                    recipeTopic: hhTopic,
                    onMetaHydrated: nil
                ) {
                    collectionsPulled += snap.collections
                    recipesPulled += snap.recipes
                    bodiesPulled += snap.bodies
                    bytesPulled += snap.bytes
                }
            }
        }

        if recipesPulled > 0 || bodiesPulled > 0 {
            await searchEngine?.invalidateVectors()
        }

        phase = .completed
        let dur = start.duration(to: .now)
        let ms = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
        return SyncCycleReport(
            usedSnapshot: usedSnapshot,
            collectionsPulled: collectionsPulled,
            recipesPulled: recipesPulled,
            bodiesPulled: bodiesPulled,
            outboxPushed: pushed,
            bytesPulled: bytesPulled,
            durationMs: ms
        )
    }

    // MARK: - Progressive 2-Stage Columnar MessagePack Snapshot

    private func pullFullSnapshot(
        scope: String,
        ownerId: String,
        householdId: String?,
        coMemberIds: [String]?,
        recipeTopic: String,
        onMetaHydrated: (@Sendable () -> Void)?
    ) async throws -> (collections: Int, recipes: Int, bodies: Int, bytes: Int) {
        phase = .pullingSnapshotMeta
        var metaPayload: [String: Any] = ["stage": "meta", "scope": scope]
        if let householdId { metaPayload["householdId"] = householdId }
        if let coMemberIds { metaPayload["coMemberIds"] = coMemberIds }
        let metaBody = try JSONSerialization.data(withJSONObject: metaPayload)

        let metaData = try await client.invokeFunction("library-snapshot", jsonBody: metaBody)
        let metaMsg = try MessagePackCodec.decode(metaData)
        guard let metaMap = metaMsg.mapValue else {
            throw SupabaseError.invalidResponse("library-snapshot meta envelope is not a map")
        }

        let colRows = ColumnarTable(from: metaMap["collections"])?.decodedRows() ?? []
        let recRows = ColumnarTable(from: metaMap["recipes"])?.decodedRows() ?? []

        let sharedTag = (scope == "household") ? householdId : nil
        let collections = colRows.compactMap { Self.collectionRecord(from: $0, sharedHouseholdId: sharedTag) }
        let (recipeCards, maxCursor) = Self.recipeCards(from: recRows)

        try repository.upsertCollectionsBatch(collections)
        try repository.upsertRecipeCardsBatch(recipeCards)

        // Progressive first-load: UI can render the library grid immediately!
        onMetaHydrated?()

        // Stage 2: recipe bodies (ingredients + instructions JSONB)
        phase = .pullingSnapshotBodies
        var bodiesPayload: [String: Any] = ["stage": "bodies", "scope": scope]
        if let householdId { bodiesPayload["householdId"] = householdId }
        if let coMemberIds { bodiesPayload["coMemberIds"] = coMemberIds }
        let bodiesReqBody = try JSONSerialization.data(withJSONObject: bodiesPayload)

        let bodiesData = try await client.invokeFunction("library-snapshot", jsonBody: bodiesReqBody)
        let bodiesMsg = try MessagePackCodec.decode(bodiesData)
        guard let bodiesMap = bodiesMsg.mapValue else {
            throw SupabaseError.invalidResponse("library-snapshot bodies envelope is not a map")
        }

        let bodyRows = ColumnarTable(from: bodiesMap["recipeBodies"])?.decodedRows() ?? []
        let bodyUpdates = bodyRows.compactMap { Self.recipeBodyUpdate(from: $0) }
        try repository.updateRecipeBodiesBatch(bodyUpdates)

        // Advance composite keyset cursor so subsequent pulls are incremental.
        if let maxCursor {
            let state = SyncStateRecord(
                topic: recipeTopic,
                highWaterMark: Self.parseTimestampMs(maxCursor.ts),
                highWaterTs: maxCursor.ts,
                highWaterId: maxCursor.id
            )
            try repository.saveSyncState(state)
        } else if let generatedAt = metaMap["generatedAt"]?.stringValue {
            let state = SyncStateRecord(
                topic: recipeTopic,
                highWaterMark: Self.parseTimestampMs(generatedAt),
                highWaterTs: generatedAt,
                highWaterId: ""
            )
            try repository.saveSyncState(state)
        }

        return (collections.count, recipeCards.count, bodyUpdates.count, metaData.count + bodiesData.count)
    }

    // MARK: - Composite (updated_at, id) Keyset Incremental Pull

    private func pullIncrementalOwn(
        ownerId: String,
        recipeTopic: String
    ) async throws -> (collections: Int, recipes: Int, bytes: Int) {
        var totalBytes = 0

        // Collections incremental pull
        let colTopic = "collections:\(ownerId)"
        let colState = try repository.getSyncState(topic: colTopic)
        var colQuery: [URLQueryItem] = [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "owner_id", value: "eq.\(ownerId)"),
            URLQueryItem(name: "order", value: "updated_at.asc,id.asc"),
        ]
        if !colState.highWaterTs.isEmpty {
            colQuery.append(URLQueryItem(name: "updated_at", value: "gte.\(colState.highWaterTs)"))
        }
        let colData = try await client.restSelect(table: "recipe_collections", queryItems: colQuery)
        totalBytes += colData.count
        let colJson = (try? JSONSerialization.jsonObject(with: colData)) as? [[String: Any]] ?? []
        let colRecords = colJson.compactMap { Self.collectionRecord(fromJSON: $0, sharedHouseholdId: nil) }
        try repository.upsertCollectionsBatch(colRecords)
        if let lastTs = colJson.last?["updated_at"] as? String {
            try repository.saveSyncState(SyncStateRecord(
                topic: colTopic,
                highWaterMark: Self.parseTimestampMs(lastTs),
                highWaterTs: lastTs,
                highWaterId: (colJson.last?["id"] as? String) ?? ""
            ))
        }

        // Recipes composite keyset pull
        var state = try repository.getSyncState(topic: recipeTopic)
        var totalRecipes = 0
        while true {
            var q: [URLQueryItem] = [
                URLQueryItem(name: "select", value: "*"),
                URLQueryItem(name: "owner_id", value: "eq.\(ownerId)"),
                URLQueryItem(name: "order", value: "updated_at.asc,id.asc"),
                URLQueryItem(name: "limit", value: String(Self.keysetPageSize)),
            ]
            if !state.highWaterTs.isEmpty {
                if !state.highWaterId.isEmpty {
                    q.append(URLQueryItem(
                        name: "or",
                        value: "(updated_at.gt.\(state.highWaterTs),and(updated_at.eq.\(state.highWaterTs),id.gt.\(state.highWaterId)))"
                    ))
                } else {
                    q.append(URLQueryItem(name: "updated_at", value: "gt.\(state.highWaterTs)"))
                }
            }
            let data = try await client.restSelect(table: "recipes", queryItems: q)
            totalBytes += data.count
            let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
            if rows.isEmpty { break }

            let records = rows.compactMap { Self.recipeRecord(fromJSON: $0) }
            try repository.upsertRecipeCardsBatch(records)
            totalRecipes += records.count

            if let last = rows.last,
               let ts = last["updated_at"] as? String,
               let id = last["id"] as? String
            {
                state = SyncStateRecord(
                    topic: recipeTopic,
                    highWaterMark: Self.parseTimestampMs(ts),
                    highWaterTs: ts,
                    highWaterId: id
                )
                try repository.saveSyncState(state)
            }
            if rows.count < Self.keysetPageSize { break }
        }

        return (colRecords.count, totalRecipes, totalBytes)
    }

    // MARK: - FIFO Outbox Push (with 25-item save_recipes_graph batching)

    public func pushOutbox(ownerId: String) async throws -> Int {
        let pending = try repository.listPendingOutbox()
        guard !pending.isEmpty else { return 0 }

        var pushed = 0
        var idx = 0
        while idx < pending.count {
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
                    let ids = run.compactMap(\.id)
                    try repository.markOutboxDone(ids: ids)
                    pushed += ids.count
                } catch {
                    if let firstId = run.first?.id {
                        try? repository.markOutboxFailed(id: firstId, error: error.localizedDescription)
                    }
                    throw error
                }
                continue
            }

            do {
                try await pushSingleEntry(entry, kind: kind, ownerId: ownerId)
                try repository.markOutboxDone(id: id)
                pushed += 1
            } catch {
                try? repository.markOutboxFailed(id: id, error: error.localizedDescription)
                throw error
            }
            idx += 1
        }
        return pushed
    }

    private func pushRecipeSaveBatch(_ run: [OutboxRecord]) async throws {
        var graphItems: [[String: Any]] = []
        for entry in run {
            guard let rec = try repository.fetchRecipeRecord(id: entry.entityId) else { continue }
            if rec.deleted {
                if !graphItems.isEmpty {
                    let rpcBody = try JSONSerialization.data(withJSONObject: ["p_recipes": graphItems])
                    try await client.rpc("save_recipes_graph", jsonBody: rpcBody)
                    graphItems.removeAll()
                }
                try await client.restDelete(table: "recipes", filterQuery: [URLQueryItem(name: "id", value: "eq.\(rec.id)")])
                continue
            }
            graphItems.append(["recipe": Self.recipeRPCPayload(rec)])
        }
        if !graphItems.isEmpty {
            let rpcBody = try JSONSerialization.data(withJSONObject: ["p_recipes": graphItems])
            try await client.rpc("save_recipes_graph", jsonBody: rpcBody)
        }
    }

    private func pushSingleEntry(_ entry: OutboxRecord, kind: OutboxKind, ownerId: String) async throws {
        switch kind {
        case .collectionSave:
            guard let rec = try repository.fetchCollectionRecord(id: entry.entityId) else { return }
            if rec.deleted {
                try await client.restDelete(table: "recipe_collections", filterQuery: [URLQueryItem(name: "id", value: "eq.\(rec.id)")])
                return
            }
            var payload: [String: Any] = [
                "id": rec.id,
                "owner_id": ownerId,
                "title": rec.title,
                "source_type": rec.sourceType,
                "is_public": rec.isPublic,
            ]
            if let v = rec.author { payload["author"] = v }
            if let v = rec.isbn { payload["isbn"] = v }
            if let v = rec.publisher { payload["publisher"] = v }
            if let v = rec.publicationYear { payload["publication_year"] = v }
            if let v = rec.description { payload["description"] = v }
            if let v = rec.notes { payload["notes"] = v }
            if let v = rec.sourceUrl { payload["source_url"] = v }
            if let v = rec.dateAccessed { payload["date_accessed"] = v }
            if let v = rec.siteName { payload["site_name"] = v }
            if let v = rec.forkedFrom { payload["forked_from"] = v }
            if let v = rec.coverImagePath { payload["cover_image_path"] = v }
            let body = try JSONSerialization.data(withJSONObject: payload)
            try await client.restUpsert(table: "recipe_collections", jsonBody: body, onConflict: "id")

        case .collectionDelete:
            try await client.restDelete(table: "recipe_collections", filterQuery: [URLQueryItem(name: "id", value: "eq.\(entry.entityId)")])

        case .recipeSave:
            try await pushRecipeSaveBatch([entry])

        case .recipeDelete:
            try await client.restDelete(table: "recipes", filterQuery: [URLQueryItem(name: "id", value: "eq.\(entry.entityId)")])

        case .recipeReorder:
            guard let rec = try repository.fetchRecipeRecord(id: entry.entityId) else { return }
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

        case .conversionRuleSave:
            let rules = try repository.listHouseConversionRules(ownerId: ownerId)
            guard let rule = rules.first(where: { $0.id == entry.entityId }) else { return }
            var params: [String: Any] = [
                "p_id": rule.id,
                "p_from_unit": rule.fromUnit,
                "p_to_unit": rule.toUnit,
                "p_factor": rule.factor,
            ]
            if let name = rule.ingredientName { params["p_ingredient_name"] = name }
            if let notes = rule.notes { params["p_notes"] = notes }
            let rpcBody = try JSONSerialization.data(withJSONObject: params)
            try await client.rpc("house_conversion_upsert", jsonBody: rpcBody)

        case .cookingEventSave:
            let events = try repository.listCookingEvents(ownerId: ownerId)
            guard let ev = events.first(where: { $0.id == entry.entityId }) else { return }
            let rec = CookingEventRecord(domain: ev, ownerId: ownerId)
            var payload: [String: Any] = [
                "id": rec.id,
                "owner_id": ownerId,
                "status": rec.status,
                "event_date": rec.eventDate,
                "adjustments": Self.parseJSONValue(rec.adjustments) ?? [],
                "photo_paths": Self.parseJSONValue(rec.photoPaths) ?? [],
            ]
            payload["recipe_id"] = rec.recipeId ?? NSNull()
            if let v = rec.occasionCategory { payload["occasion_category"] = v }
            if let v = rec.mealSlot { payload["meal_slot"] = v }
            if let v = rec.occasionNote { payload["occasion_note"] = v }
            if let v = rec.notes { payload["notes"] = v }
            if let snap = rec.recipeSnapshot, let parsed = Self.parseJSONValue(snap) {
                payload["recipe_snapshot"] = parsed
            }
            let body = try JSONSerialization.data(withJSONObject: payload)
            try await client.restUpsert(table: "cooking_events", jsonBody: body, onConflict: "id")

        case .recipeTagSave:
            let allTags = try await repository.database.writer.read { db in
                try RecipeTagRecord.fetchOne(db, key: entry.entityId)
            }
            guard let tag = allTags else { return }
            let payload: [String: Any] = [
                "id": tag.id,
                "owner_id": ownerId,
                "recipe_id": tag.recipeId,
                "label": tag.label,
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            try await client.restUpsert(table: "recipe_tags", jsonBody: body, onConflict: "owner_id,recipe_id,label")

        case .collectionNoteSave:
            let noteRec = try await repository.database.writer.read { db in
                try CollectionNoteRecord.fetchOne(db, key: entry.entityId)
            }
            guard let n = noteRec else { return }
            var payload: [String: Any] = [
                "id": n.id,
                "owner_id": ownerId,
                "title": n.title,
                "body": n.body,
                "sort_order": n.sortOrder,
            ]
            payload["collection_id"] = n.collectionId ?? NSNull()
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

    // MARK: - Wire Payload Mapping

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
            if ts > maxTs || (ts == maxTs && id > maxId) {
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
            publicationYear: row["publication_year"] as? Int,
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
            servingsAmount: row["servings_amount"] as? Double,
            servingsDescription: row["servings_description"] as? String,
            servingsAmountMax: row["servings_amount_max"] as? Double,
            sortOrder: (row["sort_order"] as? Int) ?? 0,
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

    public static func parseTimestampMs(_ iso: String?) -> Int64 {
        guard let iso, !iso.isEmpty else { return 0 }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: iso) { return Int64(d.timeIntervalSince1970 * 1000) }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: iso) { return Int64(d.timeIntervalSince1970 * 1000) }
        return 0
    }
}
