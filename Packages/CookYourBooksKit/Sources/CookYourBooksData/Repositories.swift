import CookYourBooksDomain
import Foundation
import GRDB

/// Body payload used by Stage 2 of `library-snapshot` progressive sync.
public struct RecipeBodyUpdate: Sendable, Hashable {
    public let id: String
    public let ingredientsJson: String
    public let instructionsJson: String
    public let ingredientsText: String
    public let hasContent: Bool

    public init(
        id: String,
        ingredientsJson: String,
        instructionsJson: String,
        ingredientsText: String,
        hasContent: Bool
    ) {
        self.id = id
        self.ingredientsJson = ingredientsJson
        self.instructionsJson = instructionsJson
        self.ingredientsText = ingredientsText
        self.hasContent = hasContent
    }
}

/// Primary repository façade over `CookYourBooksDatabase`.
///
/// All reads run concurrently on the GRDB WAL reader pool; writes execute inside
/// atomic SQLite transactions that update local tables and enqueue outbox entries together.
public final class LibraryRepository: Sendable {
    public let database: CookYourBooksDatabase

    public init(database: CookYourBooksDatabase) {
        self.database = database
    }

    private var writer: any DatabaseWriter { database.writer }

    // MARK: - Collections

    public func listCollectionSummaries(ownerId: String, includeHousehold: Bool = true) throws -> [CollectionSummary] {
        try writer.read { db in
            let whereClause = includeHousehold
                ? "c.deleted = 0 AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)"
                : "c.deleted = 0 AND c.owner_id = ?"
            return try CollectionSummary.fetchAll(
                db,
                sql: """
                    SELECT
                        c.id,
                        c.owner_id,
                        c.title,
                        c.source_type,
                        c.author,
                        c.cover_image_path,
                        c.is_public,
                        c.shared_with_household_id,
                        c.updated_at,
                        COALESCE(r.recipe_count, 0) AS recipe_count,
                        COALESCE(r.filled_count, 0) AS filled_count,
                        COALESCE(r.starred_count, 0) AS starred_count
                    FROM recipe_collections c
                    LEFT JOIN (
                        SELECT
                            collection_id,
                            COUNT(*) AS recipe_count,
                            SUM(CASE WHEN has_content = 1 THEN 1 ELSE 0 END) AS filled_count,
                            SUM(CASE WHEN starred = 1 THEN 1 ELSE 0 END) AS starred_count
                        FROM recipes
                        WHERE deleted = 0
                        GROUP BY collection_id
                    ) r ON r.collection_id = c.id
                    WHERE \(whereClause)
                    ORDER BY c.title COLLATE NOCASE ASC
                    """,
                arguments: [ownerId]
            )
        }
    }

    public func fetchCollection(id: String) throws -> RecipeCollection? {
        try writer.read { db in
            guard let rec = try CollectionRecord.fetchOne(
                db,
                sql: "SELECT * FROM recipe_collections WHERE id = ? AND deleted = 0",
                arguments: [id]
            ) else { return nil }
            let recipeRows = try RecipeRecord.fetchAll(
                db,
                sql: "SELECT * FROM recipes WHERE collection_id = ? AND deleted = 0 ORDER BY sort_order ASC, title COLLATE NOCASE ASC",
                arguments: [id]
            )
            return rec.toDomain(recipes: recipeRows.map { $0.toDomain() })
        }
    }

    public func fetchCollectionRecord(id: String) throws -> CollectionRecord? {
        try writer.read { db in
            try CollectionRecord.fetchOne(db, key: id)
        }
    }

    /// Saves a collection locally and atomically enqueues `collection_save` into `outbox`.
    public func saveCollection(_ collection: RecipeCollection, ownerId: String) throws {
        let now = Self.nowMs()
        let record = CollectionRecord(domain: collection, ownerId: ownerId, updatedAt: now)
        try writer.write { db in
            try record.save(db)
            try Self.enqueueOutbox(db, kind: .collectionSave, entityId: record.id, collectionId: nil, now: now)
        }
    }

    /// Soft-deletes a collection + its recipes locally and enqueues `collection_delete`.
    public func deleteCollection(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try db.execute(
                sql: "UPDATE recipe_collections SET deleted = 1, updated_at = ? WHERE id = ?",
                arguments: [now, id]
            )
            try db.execute(
                sql: "UPDATE recipes SET deleted = 1, updated_at = ? WHERE collection_id = ?",
                arguments: [now, id]
            )
            try Self.enqueueOutbox(db, kind: .collectionDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    // MARK: - Recipes

    public func listRecipeCards(collectionId: String) throws -> [RecipeCard] {
        try writer.read { db in
            try RecipeCard.fetchAll(
                db,
                sql: """
                    SELECT
                        r.id, r.collection_id, c.title AS collection_title, r.title,
                        r.description, r.time_estimate, r.book_title, r.page_numbers,
                        r.starred, r.cover_image_path, r.has_content, r.sort_order, r.updated_at
                    FROM recipes r
                    LEFT JOIN recipe_collections c ON c.id = r.collection_id
                    WHERE r.collection_id = ? AND r.deleted = 0
                    ORDER BY r.sort_order ASC, r.title COLLATE NOCASE ASC
                    """,
                arguments: [collectionId]
            )
        }
    }

    public func listAllRecipeCards(
        ownerId: String,
        starredOnly: Bool = false,
        hasContentOnly: Bool = false,
        limit: Int = 200,
        offset: Int = 0
    ) throws -> [RecipeCard] {
        try writer.read { db in
            var filters = ["r.deleted = 0", "c.deleted = 0", "(c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)"]
            if starredOnly { filters.append("r.starred = 1") }
            if hasContentOnly { filters.append("r.has_content = 1") }
            let whereSql = filters.joined(separator: " AND ")
            return try RecipeCard.fetchAll(
                db,
                sql: """
                    SELECT
                        r.id, r.collection_id, c.title AS collection_title, r.title,
                        r.description, r.time_estimate, r.book_title, r.page_numbers,
                        r.starred, r.cover_image_path, r.has_content, r.sort_order, r.updated_at
                    FROM recipes r
                    JOIN recipe_collections c ON c.id = r.collection_id
                    WHERE \(whereSql)
                    ORDER BY r.updated_at DESC, r.title COLLATE NOCASE ASC
                    LIMIT ? OFFSET ?
                    """,
                arguments: [ownerId, limit, offset]
            )
        }
    }

    public func fetchRecipe(id: String) throws -> (recipe: Recipe, collectionId: String)? {
        try writer.read { db in
            guard let rec = try RecipeRecord.fetchOne(
                db,
                sql: "SELECT * FROM recipes WHERE id = ? AND deleted = 0",
                arguments: [id]
            ) else { return nil }
            return (rec.toDomain(), rec.collectionId)
        }
    }

    public func fetchRecipeRecord(id: String) throws -> RecipeRecord? {
        try writer.read { db in
            try RecipeRecord.fetchOne(db, key: id)
        }
    }

    /// Saves a recipe locally and atomically enqueues `recipe_save`.
    public func saveRecipe(_ recipe: Recipe, collectionId: String, sortOrder: Int? = nil) throws {
        let now = Self.nowMs()
        try writer.write { db in
            let order: Int
            if let sortOrder {
                order = sortOrder
            } else if let existingOrder = try Int.fetchOne(db, sql: "SELECT sort_order FROM recipes WHERE id = ?", arguments: [recipe.id]) {
                order = existingOrder
            } else {
                let maxOrder = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sort_order), -1) FROM recipes WHERE collection_id = ?", arguments: [collectionId]) ?? -1
                order = maxOrder + 1
            }
            let record = RecipeRecord(domain: recipe, collectionId: collectionId, sortOrder: order, updatedAt: now)
            try record.save(db)
            try Self.enqueueOutbox(db, kind: .recipeSave, entityId: recipe.id, collectionId: collectionId, now: now)
        }
    }

    public func toggleStarred(recipeId: String) throws -> Bool {
        let now = Self.nowMs()
        return try writer.write { db in
            guard var rec = try RecipeRecord.fetchOne(db, key: recipeId), !rec.deleted else {
                return false
            }
            rec.starred.toggle()
            rec.updatedAt = now
            try rec.update(db)
            try Self.enqueueOutbox(db, kind: .recipeSave, entityId: rec.id, collectionId: rec.collectionId, now: now)
            return rec.starred
        }
    }

    public func reorderRecipes(collectionId: String, orderedRecipeIds: [String]) throws {
        let now = Self.nowMs()
        try writer.write { db in
            for (index, recipeId) in orderedRecipeIds.enumerated() {
                try db.execute(
                    sql: "UPDATE recipes SET sort_order = ?, updated_at = ? WHERE id = ? AND collection_id = ?",
                    arguments: [index, now, recipeId, collectionId]
                )
                try Self.enqueueOutbox(db, kind: .recipeReorder, entityId: recipeId, collectionId: collectionId, now: now)
            }
        }
    }

    public func deleteRecipe(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            let collectionId = try String.fetchOne(db, sql: "SELECT collection_id FROM recipes WHERE id = ?", arguments: [id])
            try db.execute(
                sql: "UPDATE recipes SET deleted = 1, updated_at = ? WHERE id = ?",
                arguments: [now, id]
            )
            try db.execute(sql: "DELETE FROM recipe_embeddings WHERE recipe_id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .recipeDelete, entityId: id, collectionId: collectionId, now: now)
        }
    }

    // MARK: - High-Throughput Sync Batch Upserts (No Outbox Enqueue)

    /// Bulk-upsert collections with LWW `updated_at` guard in a single WAL transaction.
    @discardableResult
    public func upsertCollectionsBatch(_ records: [CollectionRecord]) throws -> Int {
        guard !records.isEmpty else { return 0 }
        return try writer.write { db in
            var applied = 0
            let stmt = try db.makeStatement(sql: """
                INSERT INTO recipe_collections (
                    id, owner_id, title, source_type, author, isbn, publisher, publication_year,
                    description, notes, source_url, date_accessed, site_name, is_public,
                    forked_from, cover_image_path, moderation_state, moderation_reason,
                    shared_with_household_id, updated_at, deleted
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    owner_id = excluded.owner_id,
                    title = excluded.title,
                    source_type = excluded.source_type,
                    author = excluded.author,
                    isbn = excluded.isbn,
                    publisher = excluded.publisher,
                    publication_year = excluded.publication_year,
                    description = excluded.description,
                    notes = excluded.notes,
                    source_url = excluded.source_url,
                    date_accessed = excluded.date_accessed,
                    site_name = excluded.site_name,
                    is_public = excluded.is_public,
                    forked_from = excluded.forked_from,
                    cover_image_path = excluded.cover_image_path,
                    moderation_state = excluded.moderation_state,
                    moderation_reason = excluded.moderation_reason,
                    shared_with_household_id = excluded.shared_with_household_id,
                    updated_at = excluded.updated_at,
                    deleted = excluded.deleted
                WHERE excluded.updated_at >= recipe_collections.updated_at
                """)
            for r in records {
                try stmt.execute(arguments: [
                    r.id, r.ownerId, r.title, r.sourceType, r.author, r.isbn, r.publisher, r.publicationYear,
                    r.description, r.notes, r.sourceUrl, r.dateAccessed, r.siteName, r.isPublic,
                    r.forkedFrom, r.coverImagePath, r.moderationState, r.moderationReason,
                    r.sharedWithHouseholdId, r.updatedAt, r.deleted,
                ])
                applied += db.changesCount
            }
            return applied
        }
    }

    /// Stage 1 of progressive snapshot load: upsert recipe cards (preserving any existing bodies).
    @discardableResult
    public func upsertRecipeCardsBatch(_ records: [RecipeRecord]) throws -> Int {
        guard !records.isEmpty else { return 0 }
        return try writer.write { db in
            var applied = 0
            let stmt = try db.makeStatement(sql: """
                INSERT INTO recipes (
                    id, collection_id, title, servings_amount, servings_description, servings_amount_max,
                    sort_order, notes, parent_recipe_id, description, time_estimate, equipment,
                    book_title, page_numbers, source_image_text, source_url, starred,
                    cover_image_path, has_content, ingredients, instructions, ingredients_text,
                    updated_at, deleted
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    collection_id = excluded.collection_id,
                    title = excluded.title,
                    servings_amount = excluded.servings_amount,
                    servings_description = excluded.servings_description,
                    servings_amount_max = excluded.servings_amount_max,
                    sort_order = excluded.sort_order,
                    notes = excluded.notes,
                    parent_recipe_id = excluded.parent_recipe_id,
                    description = excluded.description,
                    time_estimate = excluded.time_estimate,
                    equipment = excluded.equipment,
                    book_title = excluded.book_title,
                    page_numbers = excluded.page_numbers,
                    source_image_text = excluded.source_image_text,
                    source_url = excluded.source_url,
                    starred = excluded.starred,
                    cover_image_path = excluded.cover_image_path,
                    has_content = excluded.has_content,
                    ingredients = COALESCE(excluded.ingredients, recipes.ingredients),
                    instructions = COALESCE(excluded.instructions, recipes.instructions),
                    ingredients_text = CASE WHEN excluded.ingredients IS NOT NULL THEN excluded.ingredients_text ELSE recipes.ingredients_text END,
                    updated_at = excluded.updated_at,
                    deleted = excluded.deleted
                WHERE excluded.updated_at >= recipes.updated_at
                """)
            for r in records {
                try stmt.execute(arguments: [
                    r.id, r.collectionId, r.title, r.servingsAmount, r.servingsDescription, r.servingsAmountMax,
                    r.sortOrder, r.notes, r.parentRecipeId, r.description, r.timeEstimate, r.equipment,
                    r.bookTitle, r.pageNumbers, r.sourceImageText, r.sourceUrl, r.starred,
                    r.coverImagePath, r.hasContent, r.ingredients, r.instructions, r.ingredientsText,
                    r.updatedAt, r.deleted,
                ])
                applied += db.changesCount
            }
            return applied
        }
    }

    /// Stage 2 of progressive snapshot load: attach folded JSONB bodies + recompute `ingredients_text` & FTS5.
    @discardableResult
    public func updateRecipeBodiesBatch(_ updates: [RecipeBodyUpdate]) throws -> Int {
        guard !updates.isEmpty else { return 0 }
        return try writer.write { db in
            var applied = 0
            let stmt = try db.makeStatement(sql: """
                UPDATE recipes
                SET ingredients = ?,
                    instructions = ?,
                    ingredients_text = ?,
                    has_content = ?
                WHERE id = ?
                """)
            for u in updates {
                try stmt.execute(arguments: [
                    u.ingredientsJson,
                    u.instructionsJson,
                    u.ingredientsText,
                    u.hasContent,
                    u.id,
                ])
                applied += db.changesCount
            }
            return applied
        }
    }

    // MARK: - Search Helpers (FTS5 + ID Metadata Hydration)

    /// Sub-millisecond FTS5 ranked search with automatic substring fallback for short/infix queries.
    public func searchRecipesFTS(ownerId: String, query: String, limit: Int = 200) throws -> [RecipeSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        return try writer.read { db in
            let tokens = trimmed
                .lowercased()
                .replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace)
                .map { "\($0)*" }

            var hits: [RecipeSearchHit] = []
            if !tokens.isEmpty {
                let matchExpr = tokens.joined(separator: " AND ")
                hits = try RecipeSearchHit.fetchAll(
                    db,
                    sql: """
                        SELECT
                            r.id AS recipe_id,
                            r.collection_id,
                            c.title AS collection_title,
                            r.title,
                            r.book_title,
                            r.cover_image_path,
                            r.starred,
                            r.has_content,
                            (c.shared_with_household_id IS NOT NULL) AS is_household_shared,
                            NULL AS score
                        FROM recipes_fts f
                        JOIN recipes r ON r.rowid = f.rowid
                        JOIN recipe_collections c ON c.id = r.collection_id
                        WHERE recipes_fts MATCH ?
                          AND r.deleted = 0
                          AND c.deleted = 0
                          AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)
                        ORDER BY bm25(recipes_fts, 10.0, 4.0, 2.0, 1.0, 1.5), r.has_content DESC, r.title COLLATE NOCASE ASC
                        LIMIT ?
                        """,
                    arguments: [matchExpr, ownerId, limit]
                )
            }

            // If FTS5 found fewer than limit (e.g. infix substring like "berry" in "blueberry"),
            // supplement with fast LIKE scan while deduplicating.
            if hits.count < limit {
                let pattern = "%\(trimmed.lowercased())%"
                let seen = Set(hits.map(\.recipeId))
                let remaining = limit - hits.count
                let extra = try RecipeSearchHit.fetchAll(
                    db,
                    sql: """
                        SELECT
                            r.id AS recipe_id,
                            r.collection_id,
                            c.title AS collection_title,
                            r.title,
                            r.book_title,
                            r.cover_image_path,
                            r.starred,
                            r.has_content,
                            (c.shared_with_household_id IS NOT NULL) AS is_household_shared,
                            NULL AS score
                        FROM recipes r
                        JOIN recipe_collections c ON c.id = r.collection_id
                        WHERE r.deleted = 0
                          AND c.deleted = 0
                          AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)
                          AND (LOWER(r.title) LIKE ? OR r.ingredients_text LIKE ?)
                        ORDER BY
                            CASE WHEN LOWER(r.title) LIKE ? THEN 0 ELSE 1 END,
                            r.has_content DESC,
                            r.title COLLATE NOCASE ASC
                        LIMIT ?
                        """,
                    arguments: [ownerId, pattern, pattern, pattern, remaining + seen.count]
                )
                for h in extra where !seen.contains(h.recipeId) {
                    hits.append(h)
                    if hits.count >= limit { break }
                }
            }

            return hits
        }
    }

    /// Hydrates visibility-checked search hit metadata for a specific set of recipe IDs
    /// (used by the vector semantic search engine after cosine ranking).
    public func listSearchHitsByIds(ownerId: String, ids: [String]) throws -> [RecipeSearchHit] {
        guard !ids.isEmpty else { return [] }
        return try writer.read { db in
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            var args: [any DatabaseValueConvertible] = [ownerId]
            args.append(contentsOf: ids)
            return try RecipeSearchHit.fetchAll(
                db,
                sql: """
                    SELECT
                        r.id AS recipe_id,
                        r.collection_id,
                        c.title AS collection_title,
                        r.title,
                        r.book_title,
                        r.cover_image_path,
                        r.starred,
                        r.has_content,
                        (c.shared_with_household_id IS NOT NULL) AS is_household_shared,
                        NULL AS score
                    FROM recipes r
                    JOIN recipe_collections c ON c.id = r.collection_id
                    WHERE r.deleted = 0
                      AND c.deleted = 0
                      AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)
                      AND r.id IN (\(placeholders))
                    """,
                arguments: StatementArguments(args)
            )
        }
    }

    // MARK: - Embeddings

    public func upsertEmbeddingsBatch(_ records: [RecipeEmbeddingRecord]) throws {
        guard !records.isEmpty else { return }
        try writer.write { db in
            let stmt = try db.makeStatement(sql: """
                INSERT INTO recipe_embeddings (recipe_id, embedding, text_hash, model, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(recipe_id) DO UPDATE SET
                    embedding = excluded.embedding,
                    text_hash = excluded.text_hash,
                    model = excluded.model,
                    updated_at = excluded.updated_at
                """)
            for r in records {
                try stmt.execute(arguments: [r.recipeId, r.embedding, r.textHash, r.model, r.updatedAt])
            }
        }
    }

    public func listEmbeddingVectors(ownerId: String) throws -> [(recipeId: String, embedding: Data)] {
        try writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT e.recipe_id, e.embedding
                    FROM recipe_embeddings e
                    JOIN recipes r ON r.id = e.recipe_id
                    JOIN recipe_collections c ON c.id = r.collection_id
                    WHERE r.deleted = 0
                      AND c.deleted = 0
                      AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)
                    """,
                arguments: [ownerId]
            )
            return rows.compactMap { row -> (String, Data)? in
                guard let id: String = row["recipe_id"], let blob: Data = row["embedding"] else { return nil }
                return (id, blob)
            }
        }
    }

    // MARK: - Cooking Events, Tags, Collection Notes, Conversion Rules

    public func listCookingEvents(ownerId: String, status: CookingEventStatus? = nil) throws -> [CookingEvent] {
        try writer.read { db in
            let statusSql = status != nil ? "AND status = ?" : ""
            var args: [any DatabaseValueConvertible] = [ownerId]
            if let status { args.append(status.rawValue) }
            let rows = try CookingEventRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM cooking_events
                    WHERE deleted = 0
                      AND (owner_id = ? OR shared_with_household_id IS NOT NULL)
                      \(statusSql)
                    ORDER BY event_date DESC, updated_at DESC
                    """,
                arguments: StatementArguments(args)
            )
            return rows.map { $0.toDomain() }
        }
    }

    public func saveCookingEvent(_ event: CookingEvent, ownerId: String) throws {
        let now = Self.nowMs()
        let rec = CookingEventRecord(domain: event, ownerId: ownerId, updatedAt: now)
        try writer.write { db in
            try rec.save(db)
            try Self.enqueueOutbox(db, kind: .cookingEventSave, entityId: rec.id, collectionId: nil, now: now)
        }
    }

    public func deleteCookingEvent(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try db.execute(sql: "DELETE FROM cooking_events WHERE id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .cookingEventDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    public func listTags(forRecipeId recipeId: String) throws -> [RecipeTag] {
        try writer.read { db in
            try RecipeTagRecord.fetchAll(
                db,
                sql: "SELECT * FROM recipe_tags WHERE recipe_id = ? AND deleted = 0 ORDER BY label ASC",
                arguments: [recipeId]
            ).map { $0.toDomain() }
        }
    }

    public func addTag(recipeId: String, label rawLabel: String, ownerId: String) throws -> RecipeTag {
        let tag = try RecipeTag(ownerId: ownerId, recipeId: recipeId, label: rawLabel)
        let now = Self.nowMs()
        return try writer.write { db in
            if let existing = try RecipeTagRecord.fetchOne(
                db,
                sql: "SELECT * FROM recipe_tags WHERE owner_id = ? AND recipe_id = ? AND label = ? AND deleted = 0",
                arguments: [ownerId, recipeId, tag.label]
            ) {
                return existing.toDomain()
            }
            let rec = RecipeTagRecord(id: tag.id, ownerId: ownerId, recipeId: recipeId, label: tag.label, updatedAt: now)
            try rec.save(db)
            try Self.enqueueOutbox(db, kind: .recipeTagSave, entityId: rec.id, collectionId: nil, now: now)
            return tag
        }
    }

    public func removeTag(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try db.execute(sql: "DELETE FROM recipe_tags WHERE id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .recipeTagDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    public func listAllTagsWithCounts(ownerId: String) throws -> [(label: String, count: Int)] {
        try writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT label, COUNT(DISTINCT recipe_id) AS cnt
                    FROM recipe_tags
                    WHERE deleted = 0 AND (owner_id = ? OR shared_with_household_id IS NOT NULL)
                    GROUP BY label
                    ORDER BY cnt DESC, label ASC
                    """,
                arguments: [ownerId]
            )
            return rows.compactMap { row in
                guard let label: String = row["label"], let count: Int = row["cnt"] else { return nil }
                return (label, count)
            }
        }
    }

    public func listCollectionNotes(collectionId: String) throws -> [CollectionNote] {
        try writer.read { db in
            try CollectionNoteRecord.fetchAll(
                db,
                sql: "SELECT * FROM collection_notes WHERE collection_id = ? AND deleted = 0 ORDER BY sort_order ASC, title COLLATE NOCASE ASC",
                arguments: [collectionId]
            ).map { $0.toDomain() }
        }
    }

    public func saveCollectionNote(_ note: CollectionNote, ownerId: String) throws {
        let now = Self.nowMs()
        let rec = CollectionNoteRecord(domain: note, ownerId: ownerId, updatedAt: now)
        try writer.write { db in
            try rec.save(db)
            try Self.enqueueOutbox(db, kind: .collectionNoteSave, entityId: rec.id, collectionId: rec.collectionId, now: now)
        }
    }

    public func deleteCollectionNote(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try db.execute(sql: "DELETE FROM collection_notes WHERE id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .collectionNoteDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    public func listHouseConversionRules(ownerId: String) throws -> [ConversionRule] {
        try writer.read { db in
            try ConversionRuleRecord.fetchAll(
                db,
                sql: "SELECT * FROM conversion_rules WHERE owner_id = ? AND deleted = 0 ORDER BY ingredient_name ASC, from_unit ASC",
                arguments: [ownerId]
            ).compactMap { $0.toDomain() }
        }
    }

    public func saveHouseConversionRule(_ rule: ConversionRule, ownerId: String) throws {
        let now = Self.nowMs()
        let rec = ConversionRuleRecord(domain: rule, ownerId: ownerId, updatedAt: now)
        try writer.write { db in
            try rec.save(db)
            try Self.enqueueOutbox(db, kind: .conversionRuleSave, entityId: rec.id, collectionId: nil, now: now)
        }
    }

    public func deleteHouseConversionRule(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try db.execute(sql: "DELETE FROM conversion_rules WHERE id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .conversionRuleDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    // MARK: - Recently Viewed (Local-Only)

    public func recordRecipeView(recipeId: String, source: String? = nil) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try db.execute(
                sql: "INSERT INTO recipe_views (recipe_id, viewed_at, source) VALUES (?, ?, ?)",
                arguments: [recipeId, now, source]
            )
        }
    }

    public func listRecentlyViewed(ownerId: String, limit: Int = 50) throws -> [RecipeCard] {
        try writer.read { db in
            try RecipeCard.fetchAll(
                db,
                sql: """
                    SELECT
                        r.id, r.collection_id, c.title AS collection_title, r.title,
                        r.description, r.time_estimate, r.book_title, r.page_numbers,
                        r.starred, r.cover_image_path, r.has_content, r.sort_order, r.updated_at
                    FROM (
                        SELECT recipe_id, MAX(viewed_at) AS last_viewed
                        FROM recipe_views
                        GROUP BY recipe_id
                        ORDER BY last_viewed DESC
                        LIMIT ?
                    ) rv
                    JOIN recipes r ON r.id = rv.recipe_id
                    JOIN recipe_collections c ON c.id = r.collection_id
                    WHERE r.deleted = 0
                      AND c.deleted = 0
                      AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)
                    ORDER BY rv.last_viewed DESC
                    """,
                arguments: [limit, ownerId]
            )
        }
    }

    // MARK: - Sync State & Outbox

    public func getSyncState(topic: String) throws -> SyncStateRecord {
        try writer.read { db in
            try SyncStateRecord.fetchOne(db, key: topic) ?? SyncStateRecord(topic: topic)
        }
    }

    public func saveSyncState(_ state: SyncStateRecord) throws {
        try writer.write { db in
            try state.save(db)
        }
    }

    public func resetHouseholdWatermarks(ownerId: String) throws {
        try writer.write { db in
            try db.execute(
                sql: "DELETE FROM sync_state WHERE topic LIKE ?",
                arguments: ["household_%:\(ownerId):%"]
            )
        }
    }

    public func listPendingOutbox(limit: Int = 1000) throws -> [OutboxRecord] {
        try writer.read { db in
            try OutboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM outbox ORDER BY id ASC LIMIT ?",
                arguments: [limit]
            )
        }
    }

    public func countPendingOutbox() throws -> Int {
        try writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox") ?? 0
        }
    }

    public func markOutboxDone(id: Int64) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [id])
        }
    }

    public func markOutboxDone(ids: [Int64]) throws {
        guard !ids.isEmpty else { return }
        try writer.write { db in
            let ph = Array(repeating: "?", count: ids.count).joined(separator: ",")
            try db.execute(sql: "DELETE FROM outbox WHERE id IN (\(ph))", arguments: StatementArguments(ids))
        }
    }

    public func markOutboxFailed(id: Int64, error: String) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE outbox SET attempts = attempts + 1, last_error = ? WHERE id = ?",
                arguments: [error, id]
            )
        }
    }

    public func locallyDeletedIds(kind: OutboxKind, ids: [String]) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        return try writer.read { db in
            var result: Set<String> = []
            for start in stride(from: 0, to: ids.count, by: 500) {
                let slice = Array(ids[start..<min(start + 500, ids.count)])
                let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
                var args: [any DatabaseValueConvertible] = [kind.rawValue]
                args.append(contentsOf: slice)
                args.append(kind.rawValue)
                args.append(contentsOf: slice)
                let rows = try String.fetchAll(
                    db,
                    sql: """
                        SELECT entity_id FROM outbox WHERE kind = ? AND entity_id IN (\(ph))
                        UNION
                        SELECT entity_id FROM local_delete_tombstones WHERE kind = ? AND entity_id IN (\(ph))
                        """,
                    arguments: StatementArguments(args)
                )
                result.formUnion(rows)
            }
            return result
        }
    }

    public func pruneDeleteTombstones(olderThanMs maxAgeMs: Int64 = 30 * 24 * 60 * 60 * 1000) throws {
        let cutoff = Self.nowMs() - maxAgeMs
        try writer.write { db in
            try db.execute(sql: "DELETE FROM local_delete_tombstones WHERE deleted_at < ?", arguments: [cutoff])
        }
    }

    // MARK: - Reactive Observation (SwiftUI / AsyncSequence)

    public func observeCollectionSummaries(ownerId: String, includeHousehold: Bool = true) -> AsyncThrowingStream<[CollectionSummary], Error> {
        let observation = ValueObservation.tracking { db in
            let whereClause = includeHousehold
                ? "c.deleted = 0 AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)"
                : "c.deleted = 0 AND c.owner_id = ?"
            return try CollectionSummary.fetchAll(
                db,
                sql: """
                    SELECT
                        c.id, c.owner_id, c.title, c.source_type, c.author,
                        c.cover_image_path, c.is_public, c.shared_with_household_id, c.updated_at,
                        COALESCE(r.recipe_count, 0) AS recipe_count,
                        COALESCE(r.filled_count, 0) AS filled_count,
                        COALESCE(r.starred_count, 0) AS starred_count
                    FROM recipe_collections c
                    LEFT JOIN (
                        SELECT
                            collection_id,
                            COUNT(*) AS recipe_count,
                            SUM(CASE WHEN has_content = 1 THEN 1 ELSE 0 END) AS filled_count,
                            SUM(CASE WHEN starred = 1 THEN 1 ELSE 0 END) AS starred_count
                        FROM recipes
                        WHERE deleted = 0
                        GROUP BY collection_id
                    ) r ON r.collection_id = c.id
                    WHERE \(whereClause)
                    ORDER BY c.title COLLATE NOCASE ASC
                    """,
                arguments: [ownerId]
            )
        }
        let writer = self.writer
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await value in observation.values(in: writer) {
                        continuation.yield(value)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Internal Helpers

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static func enqueueOutbox(
        _ db: Database,
        kind: OutboxKind,
        entityId: String,
        collectionId: String?,
        now: Int64
    ) throws {
        try db.execute(
            sql: "INSERT INTO outbox (kind, entity_id, collection_id, enqueued_at) VALUES (?, ?, ?, ?)",
            arguments: [kind.rawValue, entityId, collectionId, now]
        )
        if kind.isHardDelete {
            try db.execute(
                sql: "INSERT OR REPLACE INTO local_delete_tombstones (entity_id, kind, deleted_at) VALUES (?, ?, ?)",
                arguments: [entityId, kind.rawValue, now]
            )
        }
    }
}
